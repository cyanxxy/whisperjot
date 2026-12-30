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
    private readonly CredentialManagerSecretStore _credentials;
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
    private readonly FileLayoutRoot _localRoot;
    private readonly SemaphoreSlim _detectorGate = new(1, 1);
    /// <summary>Stops what nobody waits for when the app quits.</summary>
    private readonly CancellationTokenSource _lifetime = new();
    private TaskCompletionSource? _startupFinished;
    private IReadOnlyList<GgufModel>? _imported;

    private ITimer? _retentionTimer;
    private SettingsSnapshot _lastSettings;
    private readonly ServiceSwitchDrain _switchDrain;
    private int _disposed;
    private DictationState _lastState = new DictationState.Idle();

    /// <summary>Wait for the saved provider before wiring anything that can dispatch audio.</summary>
    public static async Task<WhisperJotServices> CreateAsync(SynchronizationContext owner, ILoggerFactory loggers,
        CancellationToken cancellationToken)
    {
        var identity = LoadIdentity();
        var layout = new FileLayout(AppFolders.DataRoot(identity));
        var held = DataFolderLock.TryAcquire(layout) ?? throw new DataFolderInUseException(layout.Root);
        SettingsStore? store = null;
        try
        {
            store = new SettingsStore(layout, TimeProvider.System, loggers.CreateLogger<SettingsStore>());
            if (!await store.WaitForSettingsAsync(cancellationToken))
            {
                throw new IOException("Could not read settings.json. Check file access or restore a valid settings file and reopen the app. No audio was sent.");
            }
            return new WhisperJotServices(owner, loggers, TimeProvider.System, identity, layout, held, store);
        }
        catch
        {
            store?.Dispose();
            held.Dispose();
            throw;
        }
    }

    private WhisperJotServices(SynchronizationContext owner, ILoggerFactory loggers, TimeProvider time,
        AppIdentity identity, FileLayout layout, DataFolderLock held, SettingsStore store)
    {
        _owner = owner;
        _log = loggers.CreateLogger<WhisperJotServices>();
        Identity = identity;
        Layout = layout;
        _folderLock = held;
        Settings = store;
        Dictionary = new DictionaryStore(Layout, time, loggers.CreateLogger<DictionaryStore>());
        History = new HistoryStore(Layout, loggers.CreateLogger<HistoryStore>(), time);
        LearningEvidence = new LearningStore(Layout, time, loggers.CreateLogger<LearningStore>());
        // No system lexicon yet: stopwords alone decide what is ordinary.
        Learning = new EditLearningCoordinator(
            Dictionary, LearningEvidence, () => Settings.Current.LearnFromEdits,
            logger: loggers.CreateLogger<EditLearningCoordinator>(), time: time);
        _credentials = new CredentialManagerSecretStore(Identity.SecretStoreService);
        _network = new NetworkReachability();

        // One long-lived client; PooledConnectionLifetime picks up DNS changes.
        var handler = ProviderHttp.CreateHandler();
        // Deadlines are enforced per request (TimeoutPolicy), so the client's own timeout is off.
        _http = new HttpClient(handler, disposeHandler: true) { Timeout = Timeout.InfiniteTimeSpan };
        var models = new FileLayoutRoot(Layout.Root);
        Imports = new ImportedModels(models);
        ModelDownloads = new ModelDownloads(owner);
        _speechRuntime = new GgufRuntime(
            models, BuildVersion(), () => Settings.Current.LocalDevice,
            () => TimeSpan.FromMinutes(Settings.Current.LocalModelIdleMinutes),
            () => LocalModels.BuiltIn.Concat(Imported).Any(IsInstalled), time, loggers.CreateLogger<GgufRuntime>());
        _localRoot = models;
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
            () => new WasapiCapture(loggers.CreateLogger<WasapiCapture>(), time),
            // A dictation is asked whether anyone spoke; a Retry from History is the user's own answer.
            new SpeechGatedTranscriptionService(Transcription, _speechRuntime, () => Settings.Current.SpeechGate),
            insertion, Layout)
        {
            ContextProvider = ForegroundWindow.CaptureContext,
            Time = time,
            NoiseHandlingEnabled = () => Settings.Current.NoiseHandling,
            CurrentSelection = CaptureSelection,
            SecureFieldProbe = focus.IsPasswordFieldFocusedAsync,
            Logger = loggers.CreateLogger<DictationCoordinator>(),
        });
        Coordinator.SessionUpdated += OnSessionUpdated;
        Coordinator.SessionDiscarded += (_, e) => History.Delete(DictationRecord.RecordId(e.SessionId), removeFolder: false);
        Coordinator.Changed += OnCoordinatorChanged;

        RetryQueue = new RetryQueue(
            History, Transcription, _network, () => Settings.Current.AudioRetentionDays,
            () => Settings.Current.TranscriptionProvider, time, loggers.CreateLogger<RetryQueue>())
        {
            ActiveSessionFolder = () => Coordinator.ActiveSessionFolder,
            CurrentSelection = CaptureSelection,
        };
        Coordinator.RetryQueue = RetryQueue;
        Recovery = new RecoveryScanner(
            History, Transcription, () => Settings.Current.AudioRetentionDays,
            () => Settings.Current.TranscriptionProvider, loggers.CreateLogger<RecoveryScanner>())
        {
            CurrentSelection = CaptureSelection,
            Time = time,
        };

        _time = time;
        _retention = new RetentionPolicy(Layout, time, loggers.CreateLogger<RetentionPolicy>());
        var settings = Settings.Current;
        _lastSettings = settings;
        _switchDrain = new ServiceSwitchDrain(
            () => Settings.Current.TranscriptionProvider, IsServiceReadyOrUnknown, RetryQueue.RequestDrain, time);
        RetryQueue.SwitchDrain = _switchDrain;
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
    public ISecretStore Secrets => _credentials;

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

    /// <summary>
    /// Arms the hotkey, then finishes what earlier runs left: interrupted
    /// sessions first, then the retry queue. The hotkey comes first so the user
    /// can dictate while recovery runs in the background.
    /// </summary>
    public async Task StartAsync(CancellationToken cancellationToken = default)
    {
        // A stage can complete normally even after quit (for example an
        // empty reindex). Gate each subsequent stage on the service lifetime.
        // Microsoft Learn, CreateLinkedTokenSource, 2026-12-30.
        using var startup = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, _lifetime.Token);
        var token = startup.Token;
        _startupFinished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        try
        {
            token.ThrowIfCancellationRequested();
            await Hook.StartAsync();
            token.ThrowIfCancellationRequested();
            await _workstation.StartAsync(token);
            token.ThrowIfCancellationRequested();
            await Recovery.ScanAndRecoverAsync(token);
            token.ThrowIfCancellationRequested();
            await RetryQueue.StartAsync(token);
            token.ThrowIfCancellationRequested();
            PrewarmIfChosen(Settings.Current);
            _retentionTimer = _time.CreateTimer(_ => PurgeExpiredAudio(), null, TimeSpan.Zero, RetentionInterval);
        }
        catch (TranscriptionException error) when (token.IsCancellationRequested)
        {
            // A transport can finish with its own timeout after quit.
            throw new OperationCanceledException("Startup was cancelled.", error, token);
        }
        finally
        {
            _startupFinished.SetResult();
        }
    }

    /// <summary>
    /// Deletes every History row and recording. The session in flight keeps its
    /// folder, so its words are not lost under it. Owner thread.
    /// </summary>
    /// <returns>The number of recordings left behind and whether clearing learning evidence persisted.</returns>
    public (int Stayed, bool EvidenceCleared) DeleteAllHistory()
    {
        var stayed = History.DeleteAll(removeFolders: true, sparingFolder: Coordinator.ActiveSessionFolder);
        // Wiping History also forgets the paste-last buffer, which is holding the
        // text of a dictation the user just asked to have removed from this PC.
        Coordinator.ClearLastResult();
        // The evidence is made of words from those dictations; the undo list goes with it, as on macOS.
        return (stayed, LearningEvidence.Reset());
    }

    /// <summary>Invalidates checks for a first key, which has no stored credential to delete yet.</summary>
    public long KeyRemovalGeneration { get; private set; }

    /// <summary>Removes every saved API key from Credential Manager.</summary>
    public void RemoveAllKeys()
    {
        KeyRemovalGeneration++;
        foreach (var account in Enum.GetValues<SecretAccount>())
        {
            Secrets.Delete(account);
        }
    }

    /// <summary>
    /// Sweeps recordings past the retention window, off the calling thread,
    /// under the setting when it runs: one queued before a change must not
    /// apply the old choice to audio recorded since.
    /// </summary>
    private void PurgeExpiredAudio()
    {
        _ = Task.Run(() =>
        {
            try
            {
                var purged = _retention.PurgeExpiredAudio(() =>
                    Volatile.Read(ref _disposed) == 0 ? Settings.Current.AudioRetentionDays : RetentionPolicy.KeepForever);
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
        if (trimmed.Length == 0)
        {
            return Task.FromResult<KeyCheck>(new KeyCheck.Rejected("Enter an API key."));
        }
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
            ? (provider != TranscriptionProvider.Microsoft || MicrosoftApi.ResourceNameProblem(Settings.Current.MicrosoftResource) is null)
                && Secrets.Has(account)
            : GgufRuntime.IsPresent && ChosenLocalModel(provider) is { } model && IsInstalled(model);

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

    /// <summary>The files the user imported.</summary>
    public ImportedModels Imports { get; }

    /// <summary>The model downloads the user started. They outlive the window that started them; quitting stops them. Used on the owner's thread.</summary>
    public ModelDownloads ModelDownloads { get; }

    /// <summary>Whether this build can run models on this PC at all.</summary>
    public static bool HasLocalEngine => GgufRuntime.IsPresent;

    /// <summary>Whether it can run them on a GPU.</summary>
    public static bool HasVulkan => GgufRuntime.HasVulkan;

    /// <summary>What the on-device engine has loaded, and where.</summary>
    public LocalEngineStatus LocalEngine => _speechRuntime.Status;

    /// <summary>The on-device engine's status changed. Raised on the thread pool.</summary>
    public event EventHandler? LocalEngineChanged
    {
        add => _speechRuntime.StatusChanged += value;
        remove => _speechRuntime.StatusChanged -= value;
    }

    /// <summary>The imported models. Read from disk once, and again after a change.</summary>
    public IReadOnlyList<GgufModel> Imported => _imported ??= Imports.List();

    /// <summary>The language on-device models are chosen by and told.</summary>
    public string DictationLanguage => DictationLanguages.InUse(Settings.Current, DictationLanguages.System());

    /// <summary>The model an on-device service runs; null when the chosen one is gone, and for a cloud service.</summary>
    public GgufModel? ChosenLocalModel(TranscriptionProvider provider) => provider.RunsOnThisPc()
        ? LocalModels.Chosen(provider, Settings.Current, Imported, DictationLanguages.System())
        : null;

    /// <summary>What to call the chosen service in a message: an on-device one by its model.</summary>
    public string ServiceName
    {
        get
        {
            var provider = Settings.Current.TranscriptionProvider;
            return ChosenLocalModel(provider)?.DisplayName ?? provider.DisplayName();
        }
    }

    /// <summary>Whether a model is on this PC.</summary>
    public bool IsInstalled(GgufModel model) => GgufCatalog.IsInstalled(_localRoot, model);

    /// <summary>Whether recordings can be checked for speech: the engine and its detector are both here.</summary>
    public bool HasSpeechDetector => HasLocalEngine && IsInstalled(LocalModels.SpeechDetector);

    /// <summary>
    /// Downloads a model, resuming whatever an earlier attempt left, then sends
    /// the recordings that were waiting for it. The speech detector, a megabyte,
    /// follows on its own: a model that is here is used, whatever becomes of that.
    /// </summary>
    /// <param name="model">The model.</param>
    /// <param name="progress">From 0 to 1; reported on the thread pool.</param>
    /// <param name="cancellationToken">Stops the download; the bytes so far are kept for the next try.</param>
    /// <exception cref="GgufInstallException">It could not be downloaded; the message is for the user.</exception>
    public async Task DownloadAsync(GgufModel model, IProgress<double>? progress, CancellationToken cancellationToken)
    {
        await _models.InstallAsync(model, progress, cancellationToken).ConfigureAwait(false);
        OnLocalModelArrived(model);
        _ = FollowWithSpeechDetectorAsync();
    }

    /// <summary>Never faults, so it may be fired and forgotten; quitting stops it.</summary>
    private async Task FollowWithSpeechDetectorAsync()
    {
        try
        {
            await DownloadSpeechDetectorAsync(_lifetime.Token).ConfigureAwait(false);
        }
        catch (Exception e) when (e is OperationCanceledException or ObjectDisposedException)
        {
            // Quitting; what arrived is kept for the next time.
        }
    }

    /// <summary>Downloads the speech detector. Never a reason for a model's download to fail: without it nothing is dropped.</summary>
    /// <returns>Whether it is here now.</returns>
    public async Task<bool> DownloadSpeechDetectorAsync(CancellationToken cancellationToken)
    {
        // One at a time: two models arriving together would write one partial file.
        await _detectorGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (HasSpeechDetector)
            {
                return true;
            }
            await _models.InstallAsync(LocalModels.SpeechDetector, progress: null, cancellationToken).ConfigureAwait(false);
        }
        catch (GgufInstallException e)
        {
            Log.DetectorDownloadFailed(_log, e.Message);
            return false;
        }
        finally
        {
            _detectorGate.Release();
        }
        LocalModelChanged?.Invoke(this, EventArgs.Empty);
        return true;
    }

    /// <summary>Copies in a model file the user has.</summary>
    /// <exception cref="GgufInstallException">It cannot be used; the message is for the user.</exception>
    public async Task<GgufModel> ImportAsync(string path, IProgress<double>? progress, CancellationToken cancellationToken)
    {
        // File opens, header validation and durable renames can block even
        // when all asynchronous reads complete synchronously.
        var model = await Task.Run(() => Imports.ImportAsync(path, progress, cancellationToken), cancellationToken).ConfigureAwait(false);
        _imported = null;
        OnLocalModelArrived(model);
        return model;
    }

    /// <summary>Unloads and deletes a model.</summary>
    /// <exception cref="IOException">The file is held by another program.</exception>
    public async Task RemoveAsync(GgufModel model, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(model);
        await _speechRuntime.UnloadAsync(model, cancellationToken).ConfigureAwait(false);
        if (model.IsImported)
        {
            await Task.Run(() => Imports.RemoveAsync(model, cancellationToken), cancellationToken).ConfigureAwait(false);
            _imported = null;
        }
        else
        {
            _models.Remove(model);
        }
        LocalModelChanged?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Forgets the GPUs that failed or were slow, so the next dictation tries again.</summary>
    public async Task RetryGpuAsync(CancellationToken cancellationToken)
    {
        await _speechRuntime.RetryGpuAsync(cancellationToken).ConfigureAwait(false);
        PrewarmIfChosen(Settings.Current);
    }

    private void OnLocalModelArrived(GgufModel model)
    {
        if (ChosenLocalModel(Settings.Current.TranscriptionProvider)?.Id == model.Id)
        {
            // Dictations made before the download failed "model": as on macOS, the
            // model's arrival lifts what a new key would.
            RetryQueue.RequestDrain(DrainTrigger.ApiKeyChanged);
        }
        PrewarmIfChosen(Settings.Current);
        LocalModelChanged?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>OpenRouter's transcription catalog, for the model picker; empty when it could not be read.</summary>
    public Task<IReadOnlyList<OpenRouterModel>> OpenRouterModelsAsync(CancellationToken cancellationToken) =>
        OpenRouterApi.TranscriptionModelsAsync(_http, cancellationToken);

    // CancelAsync would post the linked token's callback after a queued
    // startup continuation, allowing a new upload during quit.
    /// <summary>Stop accepting work before closing any window that may save settings.</summary>
    public void BeginTermination()
    {
        if (_lifetime.IsCancellationRequested)
        {
            return;
        }
        Coordinator.BeginTermination();
        RetryQueue.BeginTermination();
        _lifetime.Cancel();
        Settings.Changed -= OnSettingsChanged;
        _switchDrain.Dispose();
    }

    /// <summary>Lets an in-flight recording reach the disk, then releases everything.</summary>
    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) == 1)
        {
            return;
        }
        BeginTermination();
        ModelDownloads.CancelAll();
        _retentionTimer?.Dispose();
        await Coordinator.PrepareForTerminationAsync();
        // Keep ownership through any disk work that was already running.
        if (_startupFinished is { } startup)
        {
            await startup.Task;
        }
        _workstation.Dispose();
        Hook.Dispose();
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
        _lifetime.Dispose();
        _detectorGate.Dispose();
    }

    /// <summary>Resolve the user's selected destination before capture, recovery or a History action.</summary>
    public TranscriptionSelection CaptureSelection()
    {
        var settings = Settings.Current;
        return TranscriptionSelection.Capture(settings,
            settings.TranscriptionProvider == TranscriptionProvider.Gguf ? Imported : [],
            DictationLanguages.System(), () => Settings.Current, _credentials.Version);
    }

    private string? ReadKey(SecretAccount account)
    {
        try
        {
            return Secrets.Read(account);
        }
        catch (Win32Exception error)
        {
            // CredReadW (Microsoft Learn, 2026-12-30). Missing returns null
            // in the adapter. Other failures do not mean the key is invalid.
            throw new TranscriptionException(TranscriptionErrorKind.RetryManually, innerException: error);
        }
    }

    private RoutingTranscriptionService BuildTranscription(ILoggerFactory loggers, TimeProvider time, FileLayoutRoot models)
    {
        // The reachability goes to every client: it is what tells a host that
        // does not resolve from a network that is not there (HttpTransport.Map).
        var gemini = new GeminiClient(_http, () => ReadKey(SecretAccount.Gemini), time, loggers.CreateLogger<GeminiClient>(), _network);
        var cleanup = new GeminiCleanupPass(gemini, Dictionary, Settings, time, loggers.CreateLogger<GeminiCleanupPass>());
        // FLAC for Gemini, as on macOS: half the bytes, and ten minutes fit inline.
        var geminiService = new GeminiTranscriptionService(
            gemini, cleanup, Settings, Dictionary, new FlacEncoder(), time, loggers.CreateLogger<GeminiTranscriptionService>());
        // ForRequest freezes choices before encoding. A credential is read
        // only at dispatch, after the destination has been resolved.
        Func<string?> Key(SecretAccount account) => () => ReadKey(account);
        Func<string?> Pinned(TranscriptionProvider provider) => () => Settings.Current.ModelOverride(provider);
        bool Clean() => Settings.Current.SmartTranscription;
        SpokenLanguages Languages() => new(Settings.Current.SpokenLanguageCodes);
        EngineTranscriptionService Service(ITranscriptionEngine engine, IAudioEncoder encoder) => new(
            engine, encoder, cleanup, Settings, Dictionary, () => HasKeyOrUnknown(SecretAccount.Gemini), time,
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
                        loggers.CreateLogger<OpenAIEngine>(), _network, Languages),
                    flac),
                // FLAC for the three that document it, as on macOS: half the bytes.
                [TranscriptionProvider.Microsoft] = Service(
                    new MicrosoftEngine(_http, Key(SecretAccount.Microsoft), () => Settings.Current.MicrosoftResource, Clean,
                        Pinned(TranscriptionProvider.Microsoft), time, loggers.CreateLogger<MicrosoftEngine>(), _network),
                    flac),
                [TranscriptionProvider.ElevenLabs] = Service(
                    new ElevenLabsEngine(_http, Key(SecretAccount.ElevenLabs), Clean, Pinned(TranscriptionProvider.ElevenLabs), time,
                        loggers.CreateLogger<ElevenLabsEngine>(), _network, Languages),
                    flac),
                [TranscriptionProvider.Xai] = Service(
                    new GrokEngine(_http, Key(SecretAccount.Xai), Clean, Pinned(TranscriptionProvider.Xai), time,
                        loggers.CreateLogger<GrokEngine>(), _network, Languages),
                    flac),
                // WAV, which every vendor behind it takes; FLAC for Google's models, as OpenRouterApi.SendsWav says.
                [TranscriptionProvider.OpenRouter] = Service(
                    new OpenRouterEngine(_http, Key(SecretAccount.OpenRouter), Pinned(TranscriptionProvider.OpenRouter), time,
                        loggers.CreateLogger<OpenRouterEngine>(), _network, Languages),
                    new OpenRouterEncoder(() => OpenRouterApi.ResolveModel(Settings.Current.ModelOverride(TranscriptionProvider.OpenRouter)))),
                // WAV: the only container Meta's file endpoint takes.
                [TranscriptionProvider.Meta] = Service(
                    new MetaEngine(_http, Key(SecretAccount.Meta), Pinned(TranscriptionProvider.Meta), time,
                        loggers.CreateLogger<MetaEngine>(), _network),
                    wav),
            };
        // Offered only when this build carries the runtime, so nobody downloads
        // gigabytes for a model the app cannot run (scripts/build-transcribe.ps1).
        if (GgufRuntime.IsPresent)
        {
            // On this PC: the master as it is, since nothing is uploaded.
            ITranscriptionService Local(TranscriptionProvider provider) => Service(
                new LocalModelEngine(
                    () => ChosenLocalModel(provider),
                    model => LocalModels.LanguageHint(model, DictationLanguage, DictationLanguages.System()),
                    models, _speechRuntime, time),
                new RawPcmEncoder());
            services[TranscriptionProvider.Parakeet] = Local(TranscriptionProvider.Parakeet);
            services[TranscriptionProvider.Gguf] = Local(TranscriptionProvider.Gguf);
        }
        return new RoutingTranscriptionService(geminiService, services);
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
        if (!Coordinator.Handle(intent, press) && intent == HotkeyIntent.Begin)
        {
            Hook.ResetGrammar(press);
        }
    }, null);

    /// <summary>
    /// Locked or going to sleep: the recording ends now rather than behind the
    /// lock screen, and the hook is renewed, since the secure desktop takes
    /// the keyboard and the dictation key's release may never reach it.
    /// Raised on the watcher's thread. The lock is posted first: the refresh
    /// runs on the hook thread and can post the repaired release at once, and
    /// that release must not finalize ahead of the copy-only stop.
    /// </summary>
    private void OnWorkstationLeft(object? sender, EventArgs e)
    {
        _owner.Post(_ => Coordinator.WorkstationLocked(), null);
        Hook.Refresh();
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
        Hook.UpdateSession(Coordinator.HotkeySession);
        _lastState = state;
    }

    private void OnSessionUpdated(object? sender, SessionUpdatedEventArgs e)
    {
        History.IndexIfPresent(e.Meta, e.Folder);
        RetentionPolicy.PurgeAudioIfNeverKeep(e.Meta, e.Folder, Settings.Current.AudioRetentionDays, _log);
    }

    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e)
    {
        // The tone pass can change settings on a worker. Serialize effects on
        // the owner and read there, since callbacks can arrive out of order.
        // Microsoft SynchronizationContext.Post (.NET 10, 2026-12-30).
        if (SynchronizationContext.Current == _owner)
        {
            ApplySettings();
        }
        else
        {
            _owner.Post(_ => ApplySettings(), null);
        }
    }

    private void ApplySettings()
    {
        if (Volatile.Read(ref _disposed) != 0 || _lifetime.IsCancellationRequested)
        {
            return;
        }
        var before = _lastSettings;
        var current = Settings.Current;
        if (ReferenceEquals(before, current))
        {
            return;
        }
        _lastSettings = current;
        if (before.HotkeyKey != current.HotkeyKey)
        {
            Hook.SetKey(current.HotkeyKey);
        }
        if (before.DoubleTapLock != current.DoubleTapLock)
        {
            Hook.SetDoubleTapLock(current.DoubleTapLock);
        }
        if (before.AudioRetentionDays != current.AudioRetentionDays)
        {
            PurgeExpiredAudio();
        }
        if (before.LocalModelIdleMinutes != current.LocalModelIdleMinutes)
        {
            _speechRuntime.IdleChanged();
        }
        if (LocalModels.LoadsDifferently(before, current))
        {
            // Not for every switch: a model let go while idle is not loaded again by turning sounds off.
            PrewarmIfChosen(current);
        }
        if (before.TranscriptionProvider != current.TranscriptionProvider)
        {
            _switchDrain.ServiceChanged();
        }
        else if (DrainTriggerRules.ForConfigChange(before, current) is { } trigger
            && IsServiceReadyOrUnknown(current.TranscriptionProvider))
        {
            // (A local model still to be downloaded drains when it arrives.)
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
        if (!GgufRuntime.IsPresent
            || ChosenLocalModel(settings.TranscriptionProvider) is not { } model
            || !IsInstalled(model))
        {
            return;
        }
        // Never faults: the runtime logs a failed load, and the next dictation reports it.
        _ = _speechRuntime.PrewarmAsync(
            model, () => ChosenLocalModel(Settings.Current.TranscriptionProvider)?.Id == model.Id, CancellationToken.None);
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

        [LoggerMessage(Level = LogLevel.Warning, Message = "The speech detector could not be downloaded; recordings are not checked for speech ({Reason})")]
        public static partial void DetectorDownloadFailed(ILogger logger, string reason);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Sweeping expired recordings failed; the next sweep retries")]
        public static partial void PurgeFailed(ILogger logger, Exception exception);
    }
}
