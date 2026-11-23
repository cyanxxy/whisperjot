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
using System.Net;
using System.Reflection;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Identity;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Learning;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// The composition root: every service the app runs, built and wired once.
/// Both hosts (the headless harness and the WinUI app) use it, so the wiring is
/// written once. Construct and use it on the coordinator's owner thread.
/// </summary>
public sealed partial class WhisperJotServices : IAsyncDisposable
{
    /// <summary>How often expired recordings are swept.</summary>
    private static readonly TimeSpan RetentionInterval = TimeSpan.FromHours(6);

    private readonly SynchronizationContext _owner;
    private readonly ILogger _log;
    private readonly HttpClient _http;
    /// <summary>For model downloads: no automatic decompression, which would break byte ranges.</summary>
    private readonly HttpClient _downloads;
    private readonly Win32Clipboard _clipboard;
    private readonly ClipboardPaster _paster;
    private readonly NetworkReachability _network;
    private readonly RetentionPolicy _retention;
    private readonly TimeProvider _time;
    private readonly DataFolderLock _folderLock;
    private readonly WorkstationEvents _workstation;
    private readonly GgufRuntime _speechRuntime;
    private readonly GgufDownloader _models;

    /// <summary>
    /// The newest hotkey press whose intent has reached the coordinator; the
    /// grammar ignores a session-ended notice about any earlier one. Owner thread.
    /// </summary>
    private int _latestPress;
    private ITimer? _retentionTimer;
    private int _retentionDays;
    /// <summary>The settings as last seen, to tell which change came in.</summary>
    private SettingsSnapshot _lastSettings;
    private readonly ServiceSwitchDrain _switchDrain;
    private int _disposed;
    private DictationState _lastState = new DictationState.Idle();

    private WhisperJotServices(SynchronizationContext owner, ILoggerFactory loggers, TimeProvider time)
    {
        _owner = owner;
        _log = loggers.CreateLogger<WhisperJotServices>();
        Identity = LoadIdentity();
        Layout = new FileLayout(AppFolders.DataRoot(Identity));
        // Taken before anything reads or writes the folder.
        _folderLock = DataFolderLock.TryAcquire(Layout) ?? throw new DataFolderInUseException(Layout.Root);
        Settings = new SettingsStore(Layout, time, loggers.CreateLogger<SettingsStore>());
        Dictionary = new DictionaryStore(Layout, time, loggers.CreateLogger<DictionaryStore>());
        History = new HistoryStore(Layout, loggers.CreateLogger<HistoryStore>(), time);
        LearningEvidence = new LearningStore(Layout, time, loggers.CreateLogger<LearningStore>());
        // No system lexicon yet: stopwords alone decide what is ordinary.
        Learning = new EditLearningCoordinator(
            Dictionary, LearningEvidence, () => Settings.Current.LearnFromEdits,
            logger: loggers.CreateLogger<EditLearningCoordinator>(), time: time);
        Secrets = new CredentialManagerSecretStore(Identity.SecretStoreService);
        _network = new NetworkReachability();

        // One long-lived client; PooledConnectionLifetime picks up DNS changes.
        var handler = new SocketsHttpHandler
        {
            ConnectTimeout = TimeoutPolicy.Connect,
            PooledConnectionLifetime = TimeSpan.FromMinutes(5),
            // Not Brotli: its decoder had an out-of-bounds write (CVE-2026-111497,
            // GHSA-p3jp-9v83-76w9, checked 2026-11-16), and Native AOT links the
            // decoder into the executable. The services' JSON is small; gzip does.
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate,
        };
        // Deadlines are enforced per request (TimeoutPolicy), so the client's own timeout is off.
        _http = new HttpClient(handler, disposeHandler: true) { Timeout = Timeout.InfiniteTimeSpan };
        var models = new FileLayoutRoot(Layout.Root);
        _speechRuntime = new GgufRuntime(models, BuildVersion(), loggers.CreateLogger<GgufRuntime>());
        _downloads = new HttpClient(
            new SocketsHttpHandler { ConnectTimeout = TimeoutPolicy.Connect, PooledConnectionLifetime = TimeSpan.FromMinutes(5) },
            disposeHandler: true) { Timeout = Timeout.InfiniteTimeSpan };
        _models = new GgufDownloader(_downloads, models, Identity.DisplayName, time, loggers.CreateLogger<GgufDownloader>());
        Transcription = BuildTranscription(loggers, time, models);

        _clipboard = new Win32Clipboard(loggers.CreateLogger<Win32Clipboard>());
        var keyboard = new SendInputKeyboard(time);
        _paster = new ClipboardPaster(_clipboard, keyboard, time, loggers.CreateLogger<ClipboardPaster>());
        var focus = new UiaFocusInspector(loggers.CreateLogger<UiaFocusInspector>());
        var insertion = new InsertionCoordinator(
            _paster, keyboard, focus, new ForegroundWindow(), new PhysicalKeyboardState(),
            loggers.CreateLogger<InsertionCoordinator>(), time);

        Coordinator = new DictationCoordinator(owner, new DictationCoordinatorDependencies(
            () => new WasapiCapture(loggers.CreateLogger<WasapiCapture>(), time), Transcription, insertion, Layout)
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

        _time = time;
        _retention = new RetentionPolicy(Layout, time, loggers.CreateLogger<RetentionPolicy>());
        var settings = Settings.Current;
        _lastSettings = settings;
        _switchDrain = new ServiceSwitchDrain(
            () => Settings.Current.TranscriptionProvider, IsServiceReadyOrUnknown, RetryQueue.RequestDrain, time);
        _retentionDays = settings.AudioRetentionDays;
        Hook = new KeyboardHook(settings.HotkeyKey, OnHotkeyIntent, time, loggers.CreateLogger<KeyboardHook>());
        Hook.SetDoubleTapLock(settings.DoubleTapLock);
        Settings.Changed += OnSettingsChanged;
        _workstation = new WorkstationEvents(loggers.CreateLogger<WorkstationEvents>());
        _workstation.Locked += OnWorkstationLeft;
        _workstation.Suspending += OnWorkstationLeft;
        _workstation.Unlocked += OnWorkstationBack;
        _workstation.Resumed += OnWorkstationBack;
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

    /// <summary>Dictionary words learned from the user's fixes in History, and their undo.</summary>
    public EditLearningCoordinator Learning { get; }

    /// <summary>What learning has seen, and the words the user undid, which it skips.</summary>
    public LearningStore LearningEvidence { get; }

    /// <summary>API keys, in Credential Manager.</summary>
    public ISecretStore Secrets { get; }

    /// <summary>The transcription service the user picked.</summary>
    public RoutingTranscriptionService Transcription { get; }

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
        await _workstation.StartAsync(cancellationToken);
        // Recovery reindexes History from disk first, off this thread.
        await Recovery.ScanAndRecoverAsync(cancellationToken);
        await RetryQueue.StartAsync(cancellationToken);
        PrewarmIfChosen(Settings.Current);
        // As on macOS: at launch, then every six hours, and whenever the setting changes.
        _retentionTimer = _time.CreateTimer(_ => PurgeExpiredAudio(), null, TimeSpan.Zero, RetentionInterval);
    }

    /// <summary>
    /// Deletes every History row and recording. The session in flight keeps its
    /// folder, so its words are not lost under it. Owner thread.
    /// </summary>
    /// <returns>How many recordings would not go because another program has them open.</returns>
    public int DeleteAllHistory()
    {
        var stayed = History.DeleteAll(removeFolders: true, sparingFolder: Coordinator.ActiveSessionFolder);
        // Wiping History also forgets the paste-last buffer, which is holding the
        // text of a dictation the user just asked to have removed from this PC.
        Coordinator.ClearLastResult();
        // The evidence is made of words from those dictations; the undo list goes with it, as on macOS.
        LearningEvidence.Reset();
        return stayed;
    }

    /// <summary>Removes every saved API key from Credential Manager.</summary>
    public void RemoveAllKeys()
    {
        foreach (var account in Enum.GetValues<SecretAccount>())
        {
            Secrets.Delete(account);
        }
    }

    /// <summary>Sweeps recordings past the retention window, off the calling thread.</summary>
    private void PurgeExpiredAudio()
    {
        var days = Volatile.Read(ref _retentionDays);
        _ = Task.Run(() =>
        {
            try
            {
                var purged = _retention.PurgeExpiredAudio(days);
                if (purged > 0)
                {
                    Log.AudioPurged(_log, purged);
                }
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                Log.PurgeFailed(_log, e); // the next sweep retries
            }
        }, CancellationToken.None);
    }

    /// <summary>
    /// Checks <paramref name="key"/> against <paramref name="provider"/> before it is
    /// saved: a key the service rejects is never stored, one we could not check
    /// (offline, a captive portal) may be.
    /// </summary>
    public Task<KeyCheck> CheckKeyAsync(TranscriptionProvider provider, string key, CancellationToken cancellationToken)
    {
        var trimmed = key.Trim();
        string? Pinned() => Settings.Current.ModelOverride(provider);
        return provider switch
        {
            TranscriptionProvider.Gemini => new GeminiClient(_http, () => trimmed)
                .ValidateKeyAsync(Settings.Current.TranscriptionPolicy.Gemini.Endpoint, cancellationToken),
            TranscriptionProvider.OpenAI => new OpenAIEngine(_http, () => trimmed, Pinned).ValidateKeyAsync(cancellationToken),
            TranscriptionProvider.Microsoft => new MicrosoftEngine(
                    _http, () => trimmed, () => Settings.Current.MicrosoftResource, () => true, Pinned)
                .ValidateKeyAsync(cancellationToken),
            TranscriptionProvider.ElevenLabs => new ElevenLabsEngine(_http, () => trimmed, () => true, Pinned).ValidateKeyAsync(cancellationToken),
            TranscriptionProvider.Xai => new GrokEngine(_http, () => trimmed, () => true, Pinned).ValidateKeyAsync(cancellationToken),
            TranscriptionProvider.Meta => new MetaEngine(_http, () => trimmed, Pinned).ValidateKeyAsync(cancellationToken),
            TranscriptionProvider.OpenRouter => new OpenRouterEngine(_http, () => trimmed, Pinned).ValidateKeyAsync(cancellationToken),
            _ => throw new NotSupportedException($"{provider.DisplayName()} is not available on Windows yet."),
        };
    }

    /// <summary>An on-device model arrived or was removed. Raised on the thread pool.</summary>
    public event EventHandler? LocalModelChanged;

    /// <summary>
    /// Whether <paramref name="provider"/> can transcribe: its key is saved, or
    /// its model is on this PC.
    /// </summary>
    /// <exception cref="Win32Exception">Credential Manager could not be read.</exception>
    public bool IsServiceReady(TranscriptionProvider provider) =>
        provider.SecretAccount() is { } account
            ? Secrets.Has(account)
            : GgufRuntime.IsPresent && IsParakeetInstalled;

    /// <summary>
    /// Whether <paramref name="account"/> has a key, for showing: a Credential
    /// Manager that could not be read counts as "yes", so a hiccup never keeps
    /// a page from opening or asks for a key that is already there.
    /// </summary>
    public bool HasKeyOrUnknown(SecretAccount account)
    {
        try
        {
            return Secrets.Has(account);
        }
        catch (Win32Exception e)
        {
            Log.KeyCheckFailed(_log, e);
            return true;
        }
    }

    /// <summary>Whether Parakeet's model is on this PC.</summary>
    public bool IsParakeetInstalled => GgufCatalog.IsInstalled(new FileLayoutRoot(Layout.Root), ParakeetModel.V3);

    /// <summary>
    /// Downloads Parakeet's model, resuming whatever an earlier attempt left,
    /// then sends the recordings that were waiting for it.
    /// </summary>
    /// <param name="progress">From 0 to 1; reported on the thread pool.</param>
    /// <param name="cancellationToken">Stops the download; the bytes so far are kept for the next try.</param>
    /// <exception cref="GgufInstallException">It could not be downloaded; the message is for the user.</exception>
    public async Task DownloadParakeetAsync(IProgress<double>? progress, CancellationToken cancellationToken)
    {
        await _models.InstallAsync(ParakeetModel.V3, progress, cancellationToken).ConfigureAwait(false);
        if (Settings.Current.TranscriptionProvider == TranscriptionProvider.Parakeet)
        {
            // Dictations made before the download failed "model", and ones a cloud
            // service refused may be why Parakeet was chosen: as on macOS, the
            // model's arrival lifts what a new key would. With another service
            // chosen there is nothing to re-send, and it would go to that service.
            RetryQueue.RequestDrain(DrainTrigger.ApiKeyChanged);
        }
        PrewarmIfChosen(Settings.Current);
        LocalModelChanged?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Unloads and deletes Parakeet's model.</summary>
    /// <exception cref="IOException">The file is held by another program.</exception>
    public async Task RemoveParakeetAsync(CancellationToken cancellationToken)
    {
        await _speechRuntime.UnloadAsync(cancellationToken).ConfigureAwait(false);
        _models.Remove(ParakeetModel.V3);
        LocalModelChanged?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>OpenRouter's transcription catalog, for the model picker; empty when it could not be read.</summary>
    public Task<IReadOnlyList<OpenRouterModel>> OpenRouterModelsAsync(CancellationToken cancellationToken) =>
        OpenRouterApi.TranscriptionModelsAsync(_http, cancellationToken);

    /// <summary>Lets an in-flight recording reach the disk, then releases everything.</summary>
    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) == 1)
        {
            return;
        }
        Settings.Changed -= OnSettingsChanged;
        _switchDrain.Dispose();
        _retentionTimer?.Dispose();
        _workstation.Dispose();
        Hook.Dispose();
        await Coordinator.PrepareForTerminationAsync();
        Coordinator.Dispose();
        RetryQueue.Dispose();
        _speechRuntime.Dispose();
        _paster.Dispose();
        _clipboard.Dispose();
        _network.Dispose();
        _http.Dispose();
        _downloads.Dispose();
        Settings.Dispose();
        Dictionary.Dispose();
        LearningEvidence.Dispose();
        _folderLock.Dispose();
    }

    private RoutingTranscriptionService BuildTranscription(ILoggerFactory loggers, TimeProvider time, FileLayoutRoot models)
    {
        // The reachability goes to every client: it is what tells a host that
        // does not resolve from a network that is not there (HttpTransport.Map).
        var gemini = new GeminiClient(_http, () => Secrets.Read(SecretAccount.Gemini), time, loggers.CreateLogger<GeminiClient>(), _network);
        var cleanup = new GeminiCleanupPass(gemini, Dictionary, Settings, time, loggers.CreateLogger<GeminiCleanupPass>());
        // FLAC for Gemini, as on macOS: half the bytes, and ten minutes fit inline.
        var geminiService = new GeminiTranscriptionService(
            gemini, cleanup, Settings, Dictionary, new FlacEncoder(), time, loggers.CreateLogger<GeminiTranscriptionService>());
        // Keys, the model pinned in Advanced, the Azure resource and the Smart
        // switch are all read per request, so a change applies at once.
        Func<string?> Key(SecretAccount account) => () => Secrets.Read(account);
        Func<string?> Pinned(TranscriptionProvider provider) => () => Settings.Current.ModelOverride(provider);
        bool Clean() => Settings.Current.SmartTranscription;
        EngineTranscriptionService Service(ITranscriptionEngine engine, IAudioEncoder encoder) => new(
            engine, encoder, cleanup, Settings, Dictionary, () => Secrets.Has(SecretAccount.Gemini), time,
            loggers.CreateLogger<EngineTranscriptionService>());

        var flac = new FlacEncoder();
        var wav = new WavEncoder();
        var services = new Dictionary<TranscriptionProvider, ITranscriptionService>
            {
                // FLAC, as on macOS: the endpoint reference lists it first (only
                // the older speech-to-text guide omits it), and the 25 MB cap is
                // spent on raw bytes — 19 MB as WAV for a capped recording
                // against roughly half that as FLAC.
                [TranscriptionProvider.OpenAI] = Service(
                    new OpenAIEngine(_http, Key(SecretAccount.OpenAI), Pinned(TranscriptionProvider.OpenAI), time,
                        loggers.CreateLogger<OpenAIEngine>(), _network),
                    flac),
                // FLAC for the three that document it, as on macOS: half the bytes.
                [TranscriptionProvider.Microsoft] = Service(
                    new MicrosoftEngine(_http, Key(SecretAccount.Microsoft), () => Settings.Current.MicrosoftResource, Clean,
                        Pinned(TranscriptionProvider.Microsoft), time, loggers.CreateLogger<MicrosoftEngine>(), _network),
                    flac),
                [TranscriptionProvider.ElevenLabs] = Service(
                    new ElevenLabsEngine(_http, Key(SecretAccount.ElevenLabs), Clean, Pinned(TranscriptionProvider.ElevenLabs), time,
                        loggers.CreateLogger<ElevenLabsEngine>(), _network),
                    flac),
                [TranscriptionProvider.Xai] = Service(
                    new GrokEngine(_http, Key(SecretAccount.Xai), Clean, Pinned(TranscriptionProvider.Xai), time,
                        loggers.CreateLogger<GrokEngine>(), _network),
                    flac),
                // FLAC: listed by OpenRouter's guide and reference, half the bytes against its 25 MB cap.
                [TranscriptionProvider.OpenRouter] = Service(
                    new OpenRouterEngine(_http, Key(SecretAccount.OpenRouter), Pinned(TranscriptionProvider.OpenRouter), time,
                        loggers.CreateLogger<OpenRouterEngine>(), _network),
                    flac),
                // WAV: the only container Meta's file endpoint takes.
                [TranscriptionProvider.Meta] = Service(
                    new MetaEngine(_http, Key(SecretAccount.Meta), Pinned(TranscriptionProvider.Meta), time,
                        loggers.CreateLogger<MetaEngine>(), _network),
                    wav),
            };
        // Offered only when this build carries the runtime, so nobody downloads
        // 740 MB for a model the app cannot run (scripts/build-transcribe.ps1).
        if (GgufRuntime.IsPresent)
        {
            // On this PC: the master as it is, since nothing is uploaded.
            services[TranscriptionProvider.Parakeet] = Service(
                new LocalModelEngine(ParakeetModel.V3, models, _speechRuntime, time), new RawPcmEncoder());
        }
        return new RoutingTranscriptionService(geminiService, services, () => Settings.Current.TranscriptionProvider);
    }

    /// <summary>
    /// Starts a hands-free recording from the UI (the resting indicator). The
    /// dictation key or a click on the pill stops it; Esc cancels. Owner thread.
    /// </summary>
    public void StartHandsFree()
    {
        if (Coordinator.Handle(HotkeyIntent.Begin))
        {
            Coordinator.Handle(HotkeyIntent.LockIn);
        }
    }

    /// <summary>Stops a hands-free recording from the UI (a click on the pill). Owner thread.</summary>
    public void StopDictation() => Coordinator.Handle(HotkeyIntent.Finalize);

    /// <summary>The hook thread's intents, delivered on the owner thread.</summary>
    private void OnHotkeyIntent(HotkeyIntent intent, int press) => _owner.Post(_ =>
    {
        // The newest press heard of: what a session-ended notice names.
        _latestPress = Math.Max(_latestPress, press);
        var accepted = Coordinator.Handle(intent);
        if (intent == HotkeyIntent.Begin && !accepted
            && HotkeySessionSync.ShouldResetGrammar(Coordinator.State, Coordinator.IsHandsFreePending))
        {
            Hook.ResetGrammar(press);
        }
    }, null);

    /// <summary>
    /// Locked or going to sleep: the recording ends now rather than behind the
    /// lock screen, and the hook is renewed, since the secure desktop takes
    /// the keyboard and the dictation key's release may never reach it.
    /// Raised on the watcher's thread.
    /// </summary>
    private void OnWorkstationLeft(object? sender, EventArgs e)
    {
        Hook.Refresh();
        _owner.Post(_ => Coordinator.WorkstationLocked(), null);
    }

    /// <summary>
    /// Unlocked or awake: renew the hook, which feeds the grammar any release it
    /// missed and forgets keys whose release was lost while the user was away.
    /// </summary>
    private void OnWorkstationBack(object? sender, EventArgs e) => Hook.Refresh(afterAbsence: true);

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
            Hook.SessionEnded(_latestPress);
        }
        // Esc must still cancel work the grammar never saw (a recording started
        // from the pill) or no longer sees (transcribing), and only that work.
        Hook.SetExternalSessionActive(HotkeySessionSync.EscCancels(state));
        _lastState = state;
    }

    private void OnSessionUpdated(object? sender, SessionUpdatedEventArgs e)
    {
        History.Upsert(e.Meta, e.Folder);
        RetentionPolicy.PurgeAudioIfNeverKeep(e.Meta, e.Folder, Settings.Current.AudioRetentionDays, _log);
    }

    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e)
    {
        PrewarmIfChosen(e.Settings);
        Hook.SetKey(e.Settings.HotkeyKey);
        Hook.SetDoubleTapLock(e.Settings.DoubleTapLock);
        if (Interlocked.Exchange(ref _retentionDays, e.Settings.AudioRetentionDays) != e.Settings.AudioRetentionDays)
        {
            PurgeExpiredAudio();
        }
        var before = Interlocked.Exchange(ref _lastSettings, e.Settings);
        if (before.TranscriptionProvider != e.Settings.TranscriptionProvider)
        {
            _switchDrain.ServiceChanged();
        }
        else if (DrainTriggerRules.ForConfigChange(before, e.Settings) is { } trigger)
        {
            // Rows waiting on the service's model or endpoint: this is what they waited for.
            RetryQueue.RequestDrain(trigger);
        }
    }

    /// <summary>A key that could not be read counts as there: a hiccup must not keep the rows waiting.</summary>
    private bool IsServiceReadyOrUnknown(TranscriptionProvider provider)
    {
        try
        {
            return IsServiceReady(provider);
        }
        catch (Win32Exception e)
        {
            Log.KeyCheckFailed(_log, e);
            return true;
        }
    }

    /// <summary>
    /// Loads Parakeet in the background when it is the chosen service and on
    /// this PC, so the first dictation does not wait for 740 MB to load. A
    /// no-op when it is already loaded.
    /// </summary>
    private void PrewarmIfChosen(SettingsSnapshot settings)
    {
        if (settings.TranscriptionProvider != TranscriptionProvider.Parakeet || !GgufRuntime.IsPresent || !IsParakeetInstalled)
        {
            return;
        }
        // Never faults: the runtime logs a failed load, and the next dictation reports it.
        _ = _speechRuntime.PrewarmAsync(ParakeetModel.V3, CancellationToken.None);
    }

    /// <summary>
    /// This build's full version, commit included, so the GPU guard gives
    /// every new build a fresh try at the GPU.
    /// </summary>
    private static string BuildVersion() =>
        typeof(WhisperJotServices).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion
            ?? typeof(WhisperJotServices).Assembly.GetName().Version?.ToString() ?? "unknown";

    /// <summary>The app's identity, embedded from shared/identity.json.</summary>
    public static AppIdentity LoadIdentity()
    {
        using var stream = typeof(WhisperJotServices).Assembly.GetManifestResourceStream("identity.json")
            ?? throw new InvalidOperationException("identity.json is not embedded in the platform assembly.");
        using var buffer = new MemoryStream();
        stream.CopyTo(buffer);
        return AppIdentity.Parse(buffer.ToArray());
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Information, Message = "Removed {Count} expired recordings")]
        public static partial void AudioPurged(ILogger logger, int count);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Reading whether a key is saved failed")]
        public static partial void KeyCheckFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Sweeping expired recordings failed; the next sweep retries")]
        public static partial void PurgeFailed(ILogger logger, Exception exception);
    }
}
