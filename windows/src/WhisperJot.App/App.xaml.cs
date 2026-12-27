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
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using Windows.ApplicationModel.Activation;
using Windows.Graphics;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>
/// The tray app: its window is only there while open. It builds the services on the UI thread
/// (which becomes the coordinator's owner, the counterpart of @MainActor),
/// shows the tray icon and the pill, and opens the app window on demand.
/// </summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1001:Types that own disposable fields should be disposable",
    Justification = "The Application lives as long as the process; Quit releases the tray icon and the log.")]
public partial class App : Application
{
    /// <summary>How long quitting waits for the recording in flight to reach the disk.</summary>
    private static readonly TimeSpan QuitDeadline = TimeSpan.FromSeconds(5);

    private readonly AppInstance _instance;
    private Queue<AppActivationArguments>? _startupRedirects = new();
    private FileLoggerFactory? _loggers;
    private ILogger _log = NullLogger.Instance;
    private WhisperJotServices? _services;
    private TrayIcon? _tray;
    private PillWindow? _pill;
    private MainWindow? _main;
    /// <summary>The settings page last looked at, which is where Settings… opens (macOS reopens its last pane too).</summary>
    private string _lastSettingsPage = "general";
    /// <summary>Where the window sat when it was last closed, so it comes back there; forgotten when the app quits.</summary>
    private RectInt32? _lastWindowBounds;
    private EarconPlayer? _earcons;
    private DictationState _lastState = new DictationState.Idle();
    private long _sessionStarted;
    private bool _quitting;

    /// <summary>
    /// Whether the chosen service has its key, or its model on this PC; null
    /// until read, and again after a key, a model or the service changes.
    /// </summary>
    private bool? _hasKey;

    /// <param name="instance">This process's registration as the single instance.</param>
    public App(AppInstance instance)
    {
        _instance = instance;
        InitializeComponent();
        // A tray app outlives its windows: closing Settings must not end it.
        DispatcherShutdownMode = DispatcherShutdownMode.OnExplicitShutdown;
        UnhandledException += OnUnhandledException;
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Startup's top level: any failure is logged and shown, then the app exits.")]
    protected override async void OnLaunched(Microsoft.UI.Xaml.LaunchActivatedEventArgs args)
    {
        // A second launch was redirected here by Program.Main; Activated runs on a
        // background thread, so the window opens on the UI thread.
        var queue = DispatcherQueue.GetForCurrentThread();
        // AppInstance.Activated delivers redirects only. Serialize them with
        // the initial link while settings or recovery are pending (Windows App
        // SDK Activated and DispatcherQueue.TryEnqueue docs, 2026-12-27).
        _instance.Activated += (_, activation) => queue.TryEnqueue(() =>
        {
            if (_startupRedirects is { } pending)
            {
                pending.Enqueue(activation);
            }
            else
            {
                Open(activation);
            }
        });

        var identity = WhisperJotServices.LoadIdentity();
        try
        {
            _loggers = new FileLoggerFactory(AppFolders.DataRoot(identity));
            _log = _loggers.CreateLogger("App");
            CrashLog.Install(_loggers.CreateLogger("Crash"), _loggers.Dispose);
            try
            {
                Program.RegisterUnpackagedProtocol(identity);
            }
            catch (Exception e) when (Program.IsProtocolRegistrationFailure(e))
            {
                Log.ProtocolRegistrationFailed(_log, e);
            }
            var owner = SynchronizationContext.Current
                ?? throw new InvalidOperationException("The UI thread has no synchronization context.");
            _services = await WhisperJotServices.CreateAsync(owner, _loggers, CancellationToken.None);
            _pill = new PillWindow(_services);
            _earcons = new EarconPlayer(Path.Combine(AppContext.BaseDirectory, "Sounds"));
            // Silence, so it is harmless with sounds off, and it means turning
            // them on later still finds the output open.
            _earcons.WarmOutput();
            _services.Coordinator.Changed += OnCoordinatorChanged;
            _tray = new TrayIcon(
                Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"),
                identity.DisplayName,
                new TrayMenuItem[]
                {
                    new("History…", () => Show("history")),
                    new("Dictionary…", () => Show("dictionary")),
                    new("Settings…", () => Show(_main?.LastSettingsPage ?? _lastSettingsPage)),
                    TrayMenuItem.Separator,
                    new($"Quit {identity.DisplayName}", Quit),
                },
                () => Show(page: null),
                _loggers.CreateLogger<TrayIcon>());
            await _services.StartAsync();
            Log.Started(_log, _services.Layout.Root);
            // Switching service changes which key the tooltip's nudge is about.
            _services.Settings.Changed += (_, _) => queue.TryEnqueue(ForgetKeyCheck);
            _services.Secrets.Changed += (_, _) => queue.TryEnqueue(ForgetKeyCheck);
            _services.LocalModelChanged += (_, _) => queue.TryEnqueue(ForgetKeyCheck);
            RefreshTrayTooltip();
            if (!_services.Settings.Current.HasCompletedOnboarding && !HasKey(_services))
            {
                // First run: nothing works without a key. Closing the window is a
                // deliberate "I'll add it later", and it is remembered the way the
                // macOS wizard remembers it — from then on the tray icon's tooltip
                // carries the nudge instead of the window reopening every launch.
                Show("transcription");
                if (_main is { } firstRun)
                {
                    firstRun.Closed += (_, _) => CompleteOnboarding();
                }
            }
            else if (_instance.GetActivatedEventArgs() is { Kind: ExtendedActivationKind.Protocol } link)
            {
                Open(link);
            }
            if (_startupRedirects is { } pending)
            {
                while (pending.TryDequeue(out var activation))
                {
                    Open(activation);
                }
                _startupRedirects = null;
            }
        }
        catch (Exception e)
        {
            Log.StartupFailed(_log, e);
            NativeDialog.ShowError(identity.DisplayName, $"{identity.DisplayName} could not start: {e.Message}");
            Exit();
        }
    }

    private void OnCoordinatorChanged(object? sender, EventArgs e)
    {
        var state = _services!.Coordinator.State;
        if (state == _lastState)
        {
            return; // a meter update
        }
        if (state is DictationState.Warming)
        {
            _sessionStarted = TimeProvider.System.GetTimestamp();
        }
        var age = TimeProvider.System.GetElapsedTime(_sessionStarted);
        if (_services.Settings.Current.SoundsEnabled && EarconCues.For(_lastState, state, age) is { } earcon)
        {
            _earcons?.Play(earcon);
        }
        _lastState = state;
        RefreshTrayTooltip();
    }

    /// <summary>
    /// The tray icon is the app's whole resting presence on Windows, so its
    /// hover text follows the session. Meter updates are filtered out above, so
    /// this runs once per state change.
    /// </summary>
    private void RefreshTrayTooltip()
    {
        if (_services is { } services && _tray is { } tray)
        {
            tray.SetTooltip(TrayStatus.For(
                services.Identity.DisplayName, _lastState, services.Settings.Current.TranscriptionProvider, HasKey(services),
                WhisperJotServices.HasLocalEngine));
        }
    }

    private void ForgetKeyCheck()
    {
        _hasKey = null;
        RefreshTrayTooltip();
    }

    /// <summary>
    /// Read from Credential Manager once, not on every state change: the
    /// tooltip refreshes with each one, inside the coordinator's own step, and a
    /// read that fails there must not take the tooltip (or the step) down. A
    /// failed read is not remembered, and it is taken as "has a key", so a
    /// hiccup never nags the user to add a key they already added.
    /// </summary>
    private bool HasKey(WhisperJotServices services)
    {
        if (_hasKey is { } known)
        {
            return known;
        }
        try
        {
            _hasKey = services.IsServiceReady(services.Settings.Current.TranscriptionProvider);
            return _hasKey.Value;
        }
        catch (Win32Exception e)
        {
            Log.KeyCheckFailed(_log, e);
            return true;
        }
    }

    /// <summary>
    /// Remembers that setup was offered, so a user who chose to add their key
    /// later is not sent back to it at every launch.
    /// </summary>
    private void CompleteOnboarding()
    {
        if (!_quitting)
        {
            _services?.Settings.Update(settings => settings with { HasCompletedOnboarding = true });
        }
    }

    /// <summary>
    /// Opens what a launch or link asked for: whisperjot://history,
    /// whisperjot://dictionary, a settings page (whisperjot://settings/privacy),
    /// or General. A plain second launch opens the window where it was.
    /// </summary>
    private void Open(AppActivationArguments activation)
    {
        if (activation.Data is not IProtocolActivatedEventArgs { Uri: var link })
        {
            Show(page: null);
            return;
        }
        if (link.Host.Equals("history", StringComparison.OrdinalIgnoreCase)
            || link.Host.Equals("dictionary", StringComparison.OrdinalIgnoreCase))
        {
            Show(link.Host);
            return;
        }
        Show(link.AbsolutePath.Trim('/'));
    }

    /// <summary>Brings up the app window.</summary>
    /// <param name="page">The page to show (an unknown one is General), or null for the one it is on: History in a new window.</param>
    private void Show(string? page)
    {
        if (_services is null || _quitting)
        {
            return;
        }
        if (_main is null)
        {
            var window = new MainWindow(_services, _loggers!.LogFile, _lastWindowBounds);
            window.Closed += (_, _) =>
            {
                _lastSettingsPage = window.LastSettingsPage;
                _lastWindowBounds = window.RestoredBounds ?? _lastWindowBounds;
                _main = null;
            };
            _main = window;
        }
        if (page is not null)
        {
            _main.ShowPage(page);
        }
        _main.Activate();
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Quitting must reach Exit whatever disposal throws.")]
    private async void Quit()
    {
        if (_quitting)
        {
            return;
        }
        _quitting = true;
        try
        {
            _main?.Close();
            _tray?.Dispose();
            if (_services is not null)
            {
                // Waits for a recording in progress to reach the disk, but not
                // forever: a wedged audio device would otherwise leave a process
                // with no tray icon still holding the single-instance
                // registration, so the app could not be reopened without Task
                // Manager. The deadline lands in the catch below, and Exit runs
                // either way.
                await _services.DisposeAsync().AsTask().WaitAsync(QuitDeadline);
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

        [LoggerMessage(Level = LogLevel.Warning, Message = "Reading whether a key is saved failed")]
        public static partial void KeyCheckFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Error, Message = "Unhandled UI exception")]
        public static partial void Unhandled(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Registering the URL scheme for unpackaged activation failed")]
        public static partial void ProtocolRegistrationFailed(ILogger logger, Exception exception);
    }
}
