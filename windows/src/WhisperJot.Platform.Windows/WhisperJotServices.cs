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

using System.Net;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Identity;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// The composition root: every service the app runs, built and wired once.
/// Both hosts (the headless harness and the WinUI app) use it, so the wiring is
/// written once. Construct and use it on the coordinator's owner thread.
/// </summary>
public sealed partial class WhisperJotServices : IAsyncDisposable
{
    private readonly SynchronizationContext _owner;
    private readonly ILogger _log;
    private readonly HttpClient _http;
    private readonly Win32Clipboard _clipboard;
    private readonly ClipboardPaster _paster;
    private readonly NetworkReachability _network;
    private int _disposed;
    private DictationState _lastState = new DictationState.Idle();

    private WhisperJotServices(SynchronizationContext owner, ILoggerFactory loggers, TimeProvider time)
    {
        _owner = owner;
        _log = loggers.CreateLogger<WhisperJotServices>();
        Identity = LoadIdentity();
        Layout = new FileLayout(AppFolders.DataRoot(Identity));
        Settings = new SettingsStore(Layout, time, loggers.CreateLogger<SettingsStore>());
        Dictionary = new DictionaryStore(Layout, time, loggers.CreateLogger<DictionaryStore>());
        History = new HistoryStore(Layout, loggers.CreateLogger<HistoryStore>(), time);
        Secrets = new CredentialManagerSecretStore(Identity.SecretStoreService);
        _network = new NetworkReachability();

        // One long-lived client; PooledConnectionLifetime picks up DNS changes.
        var handler = new SocketsHttpHandler
        {
            ConnectTimeout = TimeoutPolicy.Connect,
            PooledConnectionLifetime = TimeSpan.FromMinutes(5),
            AutomaticDecompression = DecompressionMethods.All,
        };
        // Deadlines are enforced per request (TimeoutPolicy), so the client's own timeout is off.
        _http = new HttpClient(handler, disposeHandler: true) { Timeout = Timeout.InfiniteTimeSpan };
        Transcription = BuildTranscription(loggers, time);

        _clipboard = new Win32Clipboard();
        var keyboard = new SendInputKeyboard(time);
        _paster = new ClipboardPaster(_clipboard, keyboard, time);
        var focus = new UiaFocusInspector(loggers.CreateLogger<UiaFocusInspector>());
        var insertion = new InsertionCoordinator(
            _paster, keyboard, focus, new ForegroundWindow(), loggers.CreateLogger<InsertionCoordinator>());

        Coordinator = new DictationCoordinator(owner, new DictationCoordinatorDependencies(
            () => new WasapiCapture(loggers.CreateLogger<WasapiCapture>()), Transcription, insertion, Layout)
        {
            ContextProvider = ForegroundWindow.CaptureContext,
            Time = time,
            NoiseHandlingEnabled = () => Settings.Current.ExperimentalNoiseHandling,
            SecureFieldProbe = focus.IsPasswordFieldFocusedAsync,
            Logger = loggers.CreateLogger<DictationCoordinator>(),
        });
        Coordinator.SessionUpdated += OnSessionUpdated;
        Coordinator.SessionDiscarded += (_, e) => History.Delete(DictationRecord.RecordId(e.SessionId), removeFolder: false);
        Coordinator.Changed += OnCoordinatorChanged;

        RetryQueue = new RetryQueue(
            History, Transcription, _network, () => Settings.Current.AudioRetentionDays, time, loggers.CreateLogger<RetryQueue>())
        {
            ActiveSessionFolder = () => Coordinator.ActiveSessionFolder,
        };
        Recovery = new RecoveryScanner(
            History, Transcription, time.GetUtcNow(), () => Settings.Current.AudioRetentionDays, loggers.CreateLogger<RecoveryScanner>());

        var settings = Settings.Current;
        Hook = new KeyboardHook(settings.HotkeyKey, OnHotkeyIntent, time, loggers.CreateLogger<KeyboardHook>());
        Hook.SetDoubleTapLock(settings.DoubleTapLock);
        Settings.Changed += OnSettingsChanged;
    }

    /// <summary>Name, ids and links, from shared/identity.json.</summary>
    public AppIdentity Identity { get; }

    /// <summary>Where the data lives.</summary>
    public FileLayout Layout { get; }

    /// <summary>Settings.</summary>
    public SettingsStore Settings { get; }

    /// <summary>The Dictionary.</summary>
    public DictionaryStore Dictionary { get; }

    /// <summary>The History index.</summary>
    public HistoryStore History { get; }

    /// <summary>API keys, in Credential Manager.</summary>
    public ISecretStore Secrets { get; }

    /// <summary>The transcription service the user picked.</summary>
    public ITranscriptionService Transcription { get; }

    /// <summary>The session driver.</summary>
    public DictationCoordinator Coordinator { get; }

    /// <summary>Offline and transient re-sends.</summary>
    public RetryQueue RetryQueue { get; }

    /// <summary>Sessions a previous run left unfinished.</summary>
    public RecoveryScanner Recovery { get; }

    /// <summary>The system-wide dictation key.</summary>
    public KeyboardHook Hook { get; }

    /// <summary>Builds the services on the calling thread, which becomes the coordinator's owner.</summary>
    public static WhisperJotServices Create(SynchronizationContext owner, ILoggerFactory loggers, TimeProvider? time = null) =>
        new(owner, loggers, time ?? TimeProvider.System);

    /// <summary>
    /// Arms the hotkey, then finishes what earlier runs left: interrupted
    /// sessions first, then the retry queue. The hotkey comes first so the user
    /// can dictate while recovery runs in the background.
    /// </summary>
    public async Task StartAsync(CancellationToken cancellationToken = default)
    {
        await Hook.StartAsync();
        // Recovery reindexes History from disk first, off this thread.
        await Recovery.ScanAndRecoverAsync(cancellationToken);
        await RetryQueue.StartAsync(cancellationToken);
    }

    /// <summary>
    /// Checks <paramref name="key"/> against <paramref name="provider"/> before it is
    /// saved: a key the service rejects is never stored, one we could not check
    /// (offline, a captive portal) may be.
    /// </summary>
    public Task<KeyCheck> CheckKeyAsync(TranscriptionProvider provider, string key, CancellationToken cancellationToken)
    {
        var trimmed = key.Trim();
        return provider switch
        {
            TranscriptionProvider.Gemini => new GeminiClient(_http, () => trimmed)
                .ValidateKeyAsync(Settings.Current.TranscriptionPolicy.Gemini.Endpoint, cancellationToken),
            TranscriptionProvider.OpenAI => new OpenAIEngine(
                    _http, () => trimmed, () => Settings.Current.ModelOverride(TranscriptionProvider.OpenAI))
                .ValidateKeyAsync(cancellationToken),
            _ => throw new NotSupportedException($"{provider.DisplayName()} is not available on Windows yet."),
        };
    }

    /// <summary>Lets an in-flight recording reach the disk, then releases everything.</summary>
    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) == 1)
        {
            return;
        }
        Settings.Changed -= OnSettingsChanged;
        Hook.Dispose();
        await Coordinator.PrepareForTerminationAsync();
        Coordinator.Dispose();
        RetryQueue.Dispose();
        _paster.Dispose();
        _clipboard.Dispose();
        _network.Dispose();
        _http.Dispose();
        Settings.Dispose();
        Dictionary.Dispose();
    }

    private RoutingTranscriptionService BuildTranscription(ILoggerFactory loggers, TimeProvider time)
    {
        var gemini = new GeminiClient(_http, () => Secrets.Read(SecretAccount.Gemini), time, loggers.CreateLogger<GeminiClient>());
        var cleanup = new GeminiCleanupPass(gemini, Dictionary, Settings, time, loggers.CreateLogger<GeminiCleanupPass>());
        // FLAC for Gemini, as on macOS: half the bytes, and ten minutes fit inline.
        var geminiService = new GeminiTranscriptionService(
            gemini, cleanup, Settings, Dictionary, new FlacEncoder(), time, loggers.CreateLogger<GeminiTranscriptionService>());
        var openAI = new EngineTranscriptionService(
            new OpenAIEngine(
                _http,
                () => Secrets.Read(SecretAccount.OpenAI),
                () => Settings.Current.ModelOverride(TranscriptionProvider.OpenAI),
                time,
                loggers.CreateLogger<OpenAIEngine>()),
            // WAV: the format OpenAI's guide lists for this model.
            new WavEncoder(), cleanup, Settings, Dictionary, () => Secrets.Has(SecretAccount.Gemini), time,
            loggers.CreateLogger<EngineTranscriptionService>());
        return new RoutingTranscriptionService(
            geminiService,
            new Dictionary<TranscriptionProvider, ITranscriptionService> { [TranscriptionProvider.OpenAI] = openAI },
            () => Settings.Current.TranscriptionProvider);
    }

    /// <summary>The hook thread's intents, delivered on the owner thread.</summary>
    private void OnHotkeyIntent(HotkeyIntent intent) => _owner.Post(_ =>
    {
        var accepted = Coordinator.Handle(intent);
        if (intent == HotkeyIntent.Begin && !accepted
            && HotkeySessionSync.ShouldResetGrammar(Coordinator.State, Coordinator.IsHandsFreePending))
        {
            Hook.ResetGrammar();
        }
    }, null);

    private void OnCoordinatorChanged(object? sender, EventArgs e)
    {
        var state = Coordinator.State;
        if (state == _lastState)
        {
            return;
        }
        // Changed is raised synchronously on the owner, so the state seen here is live.
        if (HotkeySessionSync.ShouldEndGrammarSession(_lastState, state, live: state))
        {
            Hook.SessionEnded();
        }
        // Esc must still cancel work the grammar no longer sees.
        Hook.SetExternalSessionActive(state is DictationState.Finalizing or DictationState.Transcribing or DictationState.Inserting);
        _lastState = state;
    }

    private void OnSessionUpdated(object? sender, SessionUpdatedEventArgs e)
    {
        History.Upsert(e.Meta, e.Folder);
        RetentionPolicy.PurgeAudioIfNeverKeep(e.Meta, e.Folder, Settings.Current.AudioRetentionDays);
    }

    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e)
    {
        Hook.SetKey(e.Settings.HotkeyKey);
        Hook.SetDoubleTapLock(e.Settings.DoubleTapLock);
    }

    /// <summary>The app's identity, embedded from shared/identity.json.</summary>
    public static AppIdentity LoadIdentity()
    {
        using var stream = typeof(WhisperJotServices).Assembly.GetManifestResourceStream("identity.json")
            ?? throw new InvalidOperationException("identity.json is not embedded in the platform assembly.");
        using var buffer = new MemoryStream();
        stream.CopyTo(buffer);
        return AppIdentity.Parse(buffer.ToArray());
    }
}
