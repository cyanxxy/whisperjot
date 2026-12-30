// Copyright 2026 Google LLC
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
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Network;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.History;

/// <summary>Why a drain is running; it decides which failed rows are worth re-sending.</summary>
public enum DrainTrigger
{
    /// <summary>The app started.</summary>
    Launch,
    /// <summary>The network came back.</summary>
    NetworkRestored,
    /// <summary>A key was saved: "auth" walls may have lifted, and a new key has its own quota and model access.</summary>
    ApiKeyChanged,
    /// <summary>Model, endpoint or transport changed in Settings, or an on-device model arrived.</summary>
    TranscriptionConfigChanged,
}

/// <summary>What a manual Retry from History did. Every case is shown; a silent no-op reads as broken.</summary>
public enum RetryOutcome
{
    /// <summary>Re-transcribed; the new text is in History.</summary>
    Recovered,
    /// <summary>Re-transcribed, but the model stopped before the end of the audio.</summary>
    RecoveredPartly,
    /// <summary>Offline: the row now waits for the network and drains automatically.</summary>
    QueuedForNetwork,
    /// <summary>Offline after a one-time request to another service. The original service still owns automatic retries.</summary>
    WaitingForOriginalService,
    /// <summary>Offline, and the row already has its words; nothing changed.</summary>
    Offline,
    /// <summary>Account or config wall; <see cref="RetryQueue.DrainBlocked"/> has told the user which.</summary>
    Blocked,
    /// <summary>Re-transcription failed; the row carries the details.</summary>
    Failed,
    /// <summary>Re-transcription failed; the row's existing text is untouched.</summary>
    FailedKeptText,
    /// <summary>The user saved a fix while the retry ran; the fix stands.</summary>
    KeptCorrection,
    /// <summary>No audio left to transcribe, and no text either.</summary>
    AudioGone,
    /// <summary>No audio left to transcribe; the existing text is kept.</summary>
    AudioGoneKeptText,
    /// <summary>The row was deleted while the retry ran.</summary>
    Deleted,
    /// <summary>A drain is running; try again in a moment.</summary>
    Busy,
    /// <summary>The row is still being dictated or transcribed; nothing was sent.</summary>
    InFlight,
    /// <summary>The row's details could not be opened just now (another program has them); the audio is still there.</summary>
    TryAgainLater,
    /// <summary>The replacement transcript could not be saved.</summary>
    SaveFailed,
    /// <summary>A newer version of the app wrote the row's details; this one leaves them, and the audio, alone.</summary>
    FromNewerVersion,
}

/// <summary>Per-trigger rules.</summary>
public static class DrainTriggerRules
{
    /// <summary>The failed-row error codes a drain for <paramref name="trigger"/> re-sends.</summary>
    public static IReadOnlySet<string> FailedCodes(this DrainTrigger trigger)
    {
        var codes = new HashSet<string>(HistoryStore.TransientErrorCodes, StringComparer.Ordinal);
        switch (trigger)
        {
            case DrainTrigger.Launch:
                codes.UnionWith(["auth", "quota"]);
                break;
            case DrainTrigger.ApiKeyChanged:
                codes.UnionWith(["auth", "quota", "model"]);
                break;
            case DrainTrigger.TranscriptionConfigChanged:
                codes.Add("model");
                break;
        }
        return codes;
    }

    /// <summary>
    /// The drain a change to the chosen service's own settings asks for, or null.
    /// A model or endpoint change is the one fix for rows that failed "model",
    /// so only the fields that service reads count. Choosing another service is
    /// <see cref="ServiceSwitchDrain"/>'s to decide.
    /// </summary>
    /// <param name="before">The settings before the change.</param>
    /// <param name="after">The settings after it.</param>
    public static DrainTrigger? ForConfigChange(SettingsSnapshot before, SettingsSnapshot after)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        var provider = after.TranscriptionProvider;
        if (before.TranscriptionProvider != provider)
        {
            return null;
        }
        if (provider == TranscriptionProvider.Microsoft)
        {
            if (MicrosoftApi.ResourceNameProblem(after.MicrosoftResource) is not null)
            {
                return null;
            }
            // The key is scoped to the resource, even when both names are valid
            // (Microsoft Learn, Authenticate requests, checked 2026-12-27).
            if (!string.Equals(before.MicrosoftResource, after.MicrosoftResource, StringComparison.Ordinal))
            {
                return DrainTrigger.ApiKeyChanged;
            }
        }
        var changed = !string.Equals(before.ModelOverride(provider), after.ModelOverride(provider), StringComparison.Ordinal)
            || (provider == TranscriptionProvider.Gemini && before.UsableEndpoint != after.UsableEndpoint);
        return changed ? DrainTrigger.TranscriptionConfigChanged : null;
    }

    /// <summary>Whether a "quota" row may be re-sent even on the same quota day.</summary>
    public static bool MayLiftQuota(this DrainTrigger trigger) =>
        trigger is DrainTrigger.Launch or DrainTrigger.ApiKeyChanged;

    /// <summary>The bit <paramref name="trigger"/> holds in a pending mask.</summary>
    internal static int Bit(this DrainTrigger trigger) => 1 << (int)trigger;

    /// <summary>
    /// The trigger to drain next out of <paramref name="pending"/>'s bits: the
    /// lowest, so the first one declared. Order decides which trigger claims a
    /// row both of them fetch, and every drain fetches "quota", so it is pinned
    /// by shared/vectors/drain-triggers.json.
    /// </summary>
    internal static DrainTrigger? Next(int pending) =>
        pending == 0 ? null : (DrainTrigger)int.TrailingZeroCount(pending & -pending);
}

/// <summary>
/// Re-sends recordings that could not be transcribed: offline dictations, and
/// failures that a later signal (network, key change, settings change, a new
/// quota day) may have fixed.
/// </summary>
/// <remarks>
/// One drain or manual retry runs at a time. Triggers that arrive while one
/// runs are recorded and run after it rather than dropped: a key fixed during
/// a long drain must still re-open its "auth" rows. Safe to call from any thread.
/// </remarks>
[System.Diagnostics.CodeAnalysis.SuppressMessage(
    "Naming", "CA1711:Identifiers should not have incorrect suffix",
    Justification = "It is a queue of retries; the name matches the macOS app and the docs.")]
public sealed class RetryQueue : IDisposable
{
    /// <summary>Automatic attempts before a row is failed as "retry_exhausted".</summary>
    public const int MaxAttempts = 5;

    /// <summary>How long after the first real attempt automatic retries continue.</summary>
    public static readonly TimeSpan RetryWindow = TimeSpan.FromHours(24);

    private static readonly TimeSpan FallbackDuration = TimeSpan.FromSeconds(60);
    private static readonly Lazy<TimeZoneInfo> QuotaTimeZone = new(FindPacificTime);

    private readonly HistoryStore _store;
    private readonly ITranscriptionService _transcription;
    private readonly INetworkReachability _network;
    private readonly Func<int> _audioRetentionDays;
    private readonly Func<TranscriptionProvider> _currentProvider;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;
    private int _busy;
    private readonly CancellationTokenSource _lifetime = new();
    private readonly CancellationToken _stopping;

    /// <summary>Bit per <see cref="DrainTrigger"/> waiting to run.</summary>
    private int _pending;
    private int _started;
    private int _lastStatus;
    private int _connectionGeneration;
    private readonly ConcurrentQueue<string> _lateArrivals = new();

    /// <summary>Resolve the current destination once per row, before any work suspends.</summary>
    public Func<TranscriptionSelection>? CurrentSelection { get; init; }

    /// <summary>Creates the queue and starts watching the network.</summary>
    /// <param name="store">The History index.</param>
    /// <param name="transcription">The service re-sends go through.</param>
    /// <param name="network">The OS's network view.</param>
    /// <param name="audioRetentionDays">The retention setting, read per finished row.</param>
    /// <param name="currentProvider">The service chosen now, read per row.</param>
    /// <param name="time">The clock.</param>
    /// <param name="logger">Logs counts and codes, never text.</param>
    public RetryQueue(
        HistoryStore store,
        ITranscriptionService transcription,
        INetworkReachability network,
        Func<int> audioRetentionDays,
        Func<TranscriptionProvider> currentProvider,
        TimeProvider? time = null,
        ILogger<RetryQueue>? logger = null)
    {
        ArgumentNullException.ThrowIfNull(store);
        ArgumentNullException.ThrowIfNull(transcription);
        ArgumentNullException.ThrowIfNull(network);
        ArgumentNullException.ThrowIfNull(audioRetentionDays);
        ArgumentNullException.ThrowIfNull(currentProvider);
        _store = store;
        _transcription = transcription;
        _network = network;
        _audioRetentionDays = audioRetentionDays;
        _currentProvider = currentProvider;
        _time = time ?? TimeProvider.System;
        _stopping = _lifetime.Token;
        _logger = (ILogger?)logger ?? NullLogger.Instance;
        _lastStatus = (int)network.Status;
        // Watching from creation, not from Start(): the app starts the queue only
        // once crash recovery finished, and a manual Retry or key-change drain in
        // that window must already see the real path state.
        _network.StatusChanged += OnNetworkStatusChanged;
    }

    /// <summary>A drain recovered this many rows.</summary>
    public event EventHandler<RetryDrainedEventArgs>? Drained;

    /// <summary>
    /// A drain hit an account wall (key, daily quota) or a configuration wall
    /// (model, endpoint). Rows keep their promise and retry on the next signal
    /// that can lift it. Raised once per blocked drain.
    /// </summary>
    public event EventHandler<RetryBlockedEventArgs>? DrainBlocked;

    /// <summary>
    /// A request really went out and came back with words: proof the key,
    /// model and endpoint work, so the app clears a held auth or model notice.
    /// </summary>
    public event EventHandler? TranscriptionSucceeded;

    /// <summary>
    /// The live session's folder. That row belongs to the coordinator until it
    /// lets go, whatever its meta says.
    /// </summary>
    public Func<string?> ActiveSessionFolder { get; set; } = static () => null;

    /// <summary>Remembers a drain missed while moving through the service list.</summary>
    public ServiceSwitchDrain? SwitchDrain { get; set; }

    internal bool IsOnline => _network.Status.IsUsable();

    internal int ConnectionGeneration => Volatile.Read(ref _connectionGeneration);

    private bool HasPending => Volatile.Read(ref _pending) != 0 || !_lateArrivals.IsEmpty;

    internal void DidPark(Guid id, int generation)
    {
        // The reconnect may already have queried History. Catch up only this row.
        if (generation != ConnectionGeneration && IsOnline)
        {
            _lateArrivals.Enqueue(DictationRecord.RecordId(id));
            RunInBackground();
        }
    }

    private void Post(DrainTrigger trigger)
    {
        if (trigger is DrainTrigger.Launch or DrainTrigger.NetworkRestored)
        {
            Interlocked.Increment(ref _connectionGeneration);
        }
        Interlocked.Or(ref _pending, trigger.Bit());
    }

    /// <summary>Runs the launch drain and lets network-restored drains go from now on.</summary>
    public Task StartAsync(CancellationToken cancellationToken = default)
    {
        Interlocked.Exchange(ref _started, 1);
        return DrainAsync(DrainTrigger.Launch, cancellationToken);
    }

    /// <summary>
    /// Drains for <paramref name="trigger"/>. When a drain or manual retry is
    /// already running, the trigger is queued behind it and this returns at once.
    /// </summary>
    public Task DrainAsync(DrainTrigger trigger = DrainTrigger.NetworkRestored, CancellationToken cancellationToken = default)
    {
        Post(trigger);
        return RunPendingAsync(cancellationToken);
    }

    /// <summary>
    /// Drains for <paramref name="trigger"/> in the background, for callers with
    /// nothing to await it for (a key saved in Settings). Failures are logged and
    /// the next signal retries; it is a no-op once the queue is disposed.
    /// </summary>
    public void RequestDrain(DrainTrigger trigger)
    {
        Post(trigger);
        RunInBackground();
    }

    /// <summary>
    /// Manual Retry from History: always re-transcribes from the audio, for any
    /// row, including ones with text (the user asks for a second opinion, not
    /// for the stored transcript back).
    /// </summary>
    public Task<RetryOutcome> RetrySingleAsync(DictationRecord record, CancellationToken cancellationToken = default) =>
        RetrySingleAsync(record, CurrentSelection?.Invoke(), cancellationToken);

    /// <summary>Use the exact choice the user just confirmed on the visible row.</summary>
    public async Task<RetryOutcome> RetrySingleAsync(
        DictationRecord record, TranscriptionSelection? selection, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(record);
        if (!TryEnter(cancellationToken))
        {
            return RetryOutcome.Busy;
        }
        try
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(_stopping, cancellationToken);
            var provider = selection?.Provider ?? _currentProvider();
            // History shows a row as soon as it has a transcript, while the
            // coordinator is still inserting it. A re-upload then races the
            // coordinator's own final meta write.
            return IsInFlight(record) ? RetryOutcome.InFlight
                : await ProcessManualAsync(record, provider, selection, linked.Token).ConfigureAwait(false);
        }
        catch (Exception error) when (_stopping.IsCancellationRequested && !cancellationToken.IsCancellationRequested
            && error is OperationCanceledException or TranscriptionException)
        {
            // A provider can finish with its own failure after the folder
            // has changed owners. It cannot change the new owner's row.
            return RetryOutcome.Busy;
        }
        finally
        {
            Volatile.Write(ref _busy, 0);
            // The caller can cancel its retry, never a pending reconnect.
            if (HasPending)
            {
                RunInBackground();
            }
        }
    }

    /// <summary>
    /// Whether <paramref name="last"/> and <paramref name="now"/> fall on
    /// different quota days. Gemini's daily quotas reset at midnight Pacific.
    /// </summary>
    public static bool IsNewQuotaDay(DateTimeOffset last, DateTimeOffset now)
    {
        var zone = QuotaTimeZone.Value;
        return now > last
            && TimeZoneInfo.ConvertTime(last, zone).Date != TimeZoneInfo.ConvertTime(now, zone).Date;
    }

    /// <summary>Close admission before asynchronous capture teardown and cancel outstanding sends.</summary>
    public void BeginTermination()
    {
        if (!_stopping.IsCancellationRequested)
        {
            _lifetime.Cancel();
        }
    }

    /// <inheritdoc />
    public void Dispose()
    {
        _network.StatusChanged -= OnNetworkStatusChanged;
        BeginTermination();
        _lifetime.Dispose();
    }

    // Late completions still release admission after shutdown. There is no waiter
    // to wake and no semaphore that can be disposed underneath them.
    private bool TryEnter(CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return !_lifetime.IsCancellationRequested && Interlocked.CompareExchange(ref _busy, 1, 0) == 0;
    }

    // MARK: - Draining

    private async Task RunPendingAsync(CancellationToken cancellationToken)
    {
        // Whoever wins the gate drains everything pending, then re-checks after
        // releasing it, so a trigger added between the last take and the release
        // is never stranded.
        while (TryEnter(cancellationToken))
        {
            try
            {
                // A new path can retry a connection failure in the same cycle.
                // Null marks an unrelated failure, suppressed for the whole cycle.
                using var linked = CancellationTokenSource.CreateLinkedTokenSource(_stopping, cancellationToken);
                var attempted = new Dictionary<string, int?>(StringComparer.Ordinal);
                TranscriptionProvider? previous = null;
                while (HasPending && !_stopping.IsCancellationRequested)
                {
                    HashSet<string>? late = null;
                    while (_lateArrivals.TryDequeue(out var id))
                    {
                        (late ??= new(StringComparer.Ordinal)).Add(id);
                    }
                    var trigger = TakePending();
                    var provider = _currentProvider();
                    if (previous != provider)
                    {
                        attempted.Clear();
                    }
                    previous = provider;
                    await RunDrainAsync(trigger ?? DrainTrigger.NetworkRestored, trigger is null ? late : null, provider,
                        attempted, linked.Token).ConfigureAwait(false);
                }
            }
            catch (Exception error) when (_stopping.IsCancellationRequested && !cancellationToken.IsCancellationRequested
                && error is OperationCanceledException or TranscriptionException)
            {
                return;
            }
            finally
            {
                Volatile.Write(ref _busy, 0);
            }
            if (!HasPending)
            {
                return;
            }
        }
    }

    private DrainTrigger? TakePending()
    {
        while (true)
        {
            var pending = Volatile.Read(ref _pending);
            if (DrainTriggerRules.Next(pending) is not { } next)
            {
                return null;
            }
            if (Interlocked.CompareExchange(ref _pending, pending & ~next.Bit(), pending) == pending)
            {
                return next;
            }
        }
    }

    private async Task RunDrainAsync(DrainTrigger trigger, HashSet<string>? only, TranscriptionProvider provider,
        Dictionary<string, int?> attempted, CancellationToken cancellationToken)
    {
        // "quota" rows are always fetched; ProcessQueued decides whether this
        // trigger or a new quota day lets them go.
        var codes = new SortedSet<string>(trigger.FailedCodes(), StringComparer.Ordinal) { "quota", "retry_after" };
        if (trigger == DrainTrigger.ApiKeyChanged)
        {
            codes.Add("account_action");
        }
        var retryable = _store.RetryableRecords(codes).Where(r => only is null || only.Contains(r.Id)).ToList();
        if (retryable.Count == 0)
        {
            return;
        }
        var recovered = 0;
        try
        {
            foreach (var record in retryable)
            {
                if (provider != _currentProvider())
                {
                    SwitchDrain?.Skipped(provider.StableId());
                    return;
                }
                if (attempted.TryGetValue(record.Id, out var prior)
                    && (trigger is not (DrainTrigger.Launch or DrainTrigger.NetworkRestored)
                        || prior is null || prior == ConnectionGeneration))
                {
                    continue;
                }
                var result = await ProcessQueuedAsync(record, trigger, provider, codes, cancellationToken).ConfigureAwait(false);
                switch (result.Kind)
                {
                    case QueuedKind.Recovered:
                        recovered++;
                        break;
                    case QueuedKind.Transient:
                        attempted[record.Id] = result.ConnectionGeneration;
                        break;
                    case QueuedKind.Offline:
                        _logger.DrainPaused("offline");
                        return;
                    case QueuedKind.Throttled:
                        _logger.DrainPaused("rate limited");
                        return;
                    case QueuedKind.Blocked when result.Wall is { } wall:
                        // Walls apply to every remaining row: stop, keep their
                        // status, tell the user once. Never silently convert
                        // "will retry automatically" into permanent failures.
                        _logger.DrainBlocked(wall.Kind);
                        DrainBlocked?.Invoke(this, new RetryBlockedEventArgs(wall));
                        return;
                }
            }
        }
        finally
        {
            if (recovered > 0)
            {
                Drained?.Invoke(this, new RetryDrainedEventArgs(recovered));
            }
        }
    }

    private enum QueuedKind
    {
        Recovered,
        Failed,
        Skipped,
        Transient,
        Offline,
        Throttled,
        Blocked,
    }

    /// <summary>How one row of an automatic drain went; <paramref name="Wall"/> is set for <see cref="QueuedKind.Blocked"/>.</summary>
    private readonly record struct QueuedResult(QueuedKind Kind, TranscriptionException? Wall = null, int? ConnectionGeneration = null)
    {
        public static QueuedResult Recovered => new(QueuedKind.Recovered);

        public static QueuedResult Failed => new(QueuedKind.Failed);

        public static QueuedResult Skipped => new(QueuedKind.Skipped);

        public static QueuedResult Transient => new(QueuedKind.Transient);

        public static QueuedResult Offline => new(QueuedKind.Offline);

        public static QueuedResult Throttled => new(QueuedKind.Throttled);

        public static QueuedResult Blocked(TranscriptionException wall) => new(QueuedKind.Blocked, wall);
    }

    /// <summary>The automatic drain's handling of one row.</summary>
    private async Task<QueuedResult> ProcessQueuedAsync(DictationRecord record, DrainTrigger trigger,
        TranscriptionProvider provider, SortedSet<string> codes, CancellationToken cancellationToken)
    {
        var folder = record.Folder;
        var meta = SessionMetaFile.TryRead(folder);
        // The index can still describe a previous occupant of a salvaged folder.
        if (meta is null || DictationRecord.RecordId(meta.Id) != record.Id || meta.RetryAttempts >= MaxAttempts
            || !((meta.Status == SessionStatus.QueuedForRetry && meta.ErrorCode != "recovered")
                || (meta.Status == SessionStatus.Failed && meta.ErrorCode is { } code && codes.Contains(code))))
        {
            return QueuedResult.Skipped;
        }
        // A spent daily quota stays spent until the quota day turns over:
        // re-sending on every network flap just re-hits the wall.
        if (meta.RetryNotBefore > _time.GetUtcNow())
        {
            return QueuedResult.Skipped;
        }
        // Every newly observed quota failure stamps LastRetryAt, even for
        // providers without a configurable endpoint. Keep legacy launch behavior.
        var mayLiftQuota = trigger == DrainTrigger.ApiKeyChanged || (trigger.MayLiftQuota() && meta.LastRetryAt is null);
        if (meta is { Status: SessionStatus.Failed, ErrorCode: "quota" } && !mayLiftQuota
            && !IsNewQuotaDay(meta.LastRetryAt ?? meta.StartedAt, _time.GetUtcNow()))
        {
            return QueuedResult.Skipped;
        }
        // The transcript already exists (crash after transcription, audio since
        // purged): recover the words instead of dead-ending on missing audio.
        if (meta.RawTranscript is not null)
        {
            var recovered = meta with { Status = SessionStatus.Recovered, ErrorCode = meta.TranscriptCode(meta.IsPartial) };
            if (!_store.Persist(recovered, folder))
            {
                return QueuedResult.Skipped;
            }
            _store.PurgeIfOwned(recovered, folder, _audioRetentionDays());
            return QueuedResult.Recovered;
        }
        var audio = FileLayout.HasAudio(folder);
        if (audio is null)
        {
            return QueuedResult.Skipped;
        }
        if (audio == false)
        {
            Fail(meta, folder, "audio_purged", null);
            return QueuedResult.Failed;
        }
        // Waits, promise intact, for the service it was made for; Retry in
        // History sends it to the one chosen now.
        var selection = CurrentSelection?.Invoke();
        if (!meta.MayGoTo(provider) || _currentProvider() != provider
            || (selection is not null && (selection.Provider != provider || !meta.MayGoTo(selection)))
            || (selection is null && (meta.RequestedModel is not null || meta.EndpointId is not null)))
        {
            SwitchDrain?.Skipped(meta.Provider);
            return QueuedResult.Skipped;
        }
        if (meta.FirstRetryAt is { } first && _time.GetUtcNow() - first >= RetryWindow)
        {
            Fail(meta, folder, "retry_exhausted", "Stopped retrying automatically after 24 hours. Retry to try again.");
            return QueuedResult.Failed;
        }

        var generation = ConnectionGeneration;
        try
        {
            var transcribed = await TranscribeAsync(meta, folder, provider, selection, cancellationToken).ConfigureAwait(false);
            return Finish(transcribed, folder) ? QueuedResult.Recovered : QueuedResult.Skipped;
        }
        catch (Exception error) when (!cancellationToken.IsCancellationRequested)
        {
            switch (RetryDisposition.Classify(error, IsOnline))
            {
                case RetryDisposition.Offline:
                    return QueuedResult.Offline;
                case RetryDisposition.Throttled:
                    if (error is TranscriptionException { RetryNotBefore: { } date })
                    {
                        SaveWait(meta, folder, "retry_after", date, ((TranscriptionException)error).Detail);
                    }
                    return QueuedResult.Throttled;
                case RetryDisposition.AccountWall wall:
                    if (wall.Code is "quota" or "account_action")
                    {
                        SaveWait(meta, folder, wall.Code, detail: wall.Error.Detail);
                    }
                    else
                    {
                        _store.Persist(meta with { LastRetryAt = _time.GetUtcNow() }, folder);
                    }
                    return QueuedResult.Blocked(wall.Error);
                case RetryDisposition.ConfigWall config:
                    Fail(meta, folder, "model", config.Message);
                    return QueuedResult.Blocked(error as TranscriptionException
                        ?? new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, config.Message));
                case RetryDisposition.Permanent when error is TranscriptionException { Kind: TranscriptionErrorKind.EmptyTranscript }:
                    // One silent answer is an attempt, not a verdict, and the row
                    // keeps the code that says what it waits for. A row from before
                    // Provider was recorded may be answered by another service than
                    // it was made for, which may not know its language.
                    return SpendAttempt(meta, folder, "empty", keepingCode: true);
                case RetryDisposition.Permanent permanent:
                    Fail(meta, folder, permanent.Code, permanent.Message);
                    _logger.PermanentFailure(meta.Id, permanent.Code);
                    return QueuedResult.Failed;
                case RetryDisposition.Transient transient:
                    // Server replies also use Network. Only a transport failure
                    // can benefit from a new path in this same drain.
                    var connection = error is OperationCanceledException
                        or TranscriptionException { Kind: TranscriptionErrorKind.Timeout }
                        or TranscriptionException { Kind: TranscriptionErrorKind.Network, InnerException: HttpRequestException }
                        or TranscriptionException { Kind: TranscriptionErrorKind.Network, Detail: null };
                    return SpendAttempt(meta, folder, transient.Code) with { ConnectionGeneration = connection ? generation : null };
                default:
                    throw new InvalidOperationException("Unknown retry disposition.");
            }
        }
    }

    /// <summary>
    /// Counts one drain's failure against the row's budget. Queued rows stay
    /// queued; failed rows carry a code that a later drain picks up again.
    /// </summary>
    private QueuedResult SpendAttempt(SessionMeta meta, string folder, string code, bool keepingCode = false)
    {
        var at = _time.GetUtcNow();
        var attempts = (meta.RetryAttempts ?? 0) + 1;
        // The window starts at the first real attempt, not at startedAt, so a
        // long offline stretch does not eat an old row's budget.
        var first = meta.FirstRetryAt ?? at;
        var counted = meta with { RetryAttempts = attempts, FirstRetryAt = first, LastRetryAt = at };
        if (attempts >= MaxAttempts || at - first >= RetryWindow)
        {
            _logger.RetryExhausted(meta.Id, attempts, code);
            Fail(counted, folder, "retry_exhausted",
                $"Stopped retrying automatically after {attempts} attempts (last error: {code}). Retry to try again.");
            return QueuedResult.Failed;
        }
        _store.Persist(counted.Status == SessionStatus.Failed && !keepingCode ? counted with { ErrorCode = code } : counted, folder);
        return QueuedResult.Transient;
    }

    /// <summary>The user's manual Retry of one row: force a re-transcription from audio.</summary>
    private async Task<RetryOutcome> ProcessManualAsync(DictationRecord record, TranscriptionProvider provider, TranscriptionSelection? selection, CancellationToken cancellationToken)
    {
        var folder = record.Folder;
        var (meta, failure) = SessionMetaFile.Read(folder);
        if (meta is null)
        {
            if (!Directory.Exists(folder))
            {
                return RetryOutcome.Deleted;
            }
            if (failure is MetaReadFailure.Unreadable && File.Exists(FileLayout.AudioPcm(folder)))
            {
                // Held by a scanner or backup agent for now; the recording is
                // still here, so "gone" would be untrue.
                return RetryOutcome.TryAgainLater;
            }
            if (failure is MetaReadFailure.Unrecognized)
            {
                // Retrying would rewrite the file in this build's shape and
                // drop whatever the newer one added.
                return RetryOutcome.FromNewerVersion;
            }
            return record.DisplayText.Length > 0 ? RetryOutcome.AudioGoneKeptText : RetryOutcome.AudioGone;
        }
        if (DictationRecord.RecordId(meta.Id) != record.Id)
        {
            return RetryOutcome.Deleted;
        }
        meta = _store.ReconcileTranscript(meta, folder);
        var hadText = meta.RawTranscript is not null || record.DisplayText.Length > 0;
        var audio = FileLayout.HasAudio(folder);
        if (audio is null)
        {
            return RetryOutcome.TryAgainLater;
        }
        if (audio == false)
        {
            if (hadText)
            {
                return RetryOutcome.AudioGoneKeptText;
            }
            Fail(meta, folder, "audio_purged", null);
            return RetryOutcome.AudioGone;
        }

        // Asking again starts a new budget, or a day-old row would be given up
        // on at the very reconnect the notice promised to send it on.
        var sameTarget = selection is null ? meta.MayGoTo(provider) && meta.EndpointId is null && meta.RequestedModel is null
            : meta.MayGoTo(selection);
        var manualOnly = meta.Status == SessionStatus.Cancelled
            || meta.ErrorCode is "manual_retry" or "meta_unreadable" or RecoveryTriage.RecoveredCode;
        meta = meta with { RetryAttempts = null, FirstRetryAt = null, RetryNotBefore = null };
        var attempt = selection is null ? meta with { Provider = provider.StableId() } : meta.Bind(selection);
        try
        {
            var transcribed = await TranscribeAsync(attempt, folder, provider, selection, cancellationToken, askedForAgain: true).ConfigureAwait(false);
            if (!Directory.Exists(folder))
            {
                return RetryOutcome.Deleted;
            }
            // A second opinion that stopped early replaces only a transcript
            // that had as well, and heard less.
            if (transcribed.IsPartial && meta.RawTranscript is { } had
                && !(meta.IsPartial && transcribed.RawTranscript!.Length > had.Length))
            {
                _logger.ManualRetryKeptText(nameof(SessionMeta.IsPartial));
                return RetryOutcome.FailedKeptText;
            }
            // `transcribed` is built from meta read before the upload. Written
            // blindly, it would put back the text the user corrected meanwhile,
            // and nothing would say so.
            switch (_store.PersistUnlessCorrected(transcribed, meta.CleanedTranscript, folder))
            {
                case RetryWrite.Corrected:
                    _logger.ManualRetryKeptCorrection(meta.Id);
                    return RetryOutcome.KeptCorrection;
                case RetryWrite.WriteFailed:
                    return RetryOutcome.SaveFailed;
                case RetryWrite.Deleted:
                    return RetryOutcome.Deleted;
                default:
                    _store.PurgeIfOwned(transcribed, folder, _audioRetentionDays());
                    return transcribed.IsPartial ? RetryOutcome.RecoveredPartly : RetryOutcome.Recovered;
            }
        }
        catch (Exception error) when (!cancellationToken.IsCancellationRequested)
        {
            if (!Directory.Exists(folder))
            {
                return RetryOutcome.Deleted;
            }
            var disposition = RetryDisposition.Classify(error, IsOnline);
            if (hadText)
            {
                // Never lose words: a failed second opinion must not cost the
                // first one. The row, its text and its status stay as they were.
                _logger.ManualRetryKeptText(disposition.GetType().Name);
                switch (disposition)
                {
                    case RetryDisposition.Offline:
                        return RetryOutcome.Offline;
                    case RetryDisposition.AccountWall wall:
                        DrainBlocked?.Invoke(this, new RetryBlockedEventArgs(wall.Error));
                        return RetryOutcome.Blocked;
                    default:
                        return RetryOutcome.FailedKeptText;
                }
            }
            // The one-shot choice did not succeed. In particular, never turn
            // an older manual-only interruption into an automatic upload.
            if (!sameTarget || manualOnly)
            {
                if (disposition is RetryDisposition.AccountWall blocked)
                {
                    DrainBlocked?.Invoke(this, new RetryBlockedEventArgs(blocked.Error));
                    return RetryOutcome.Blocked;
                }
                return disposition is RetryDisposition.Offline
                    ? sameTarget ? RetryOutcome.Offline : RetryOutcome.WaitingForOriginalService
                    : RetryOutcome.Failed;
            }
            switch (disposition)
            {
                case RetryDisposition.Offline:
                    // Make the promise true: the row now drains on reconnect.
                    if (!_store.Persist(meta with { Status = SessionStatus.QueuedForRetry, ErrorCode = "offline" }, folder))
                    {
                        return RetryOutcome.Deleted;
                    }
                    return RetryOutcome.QueuedForNetwork;
                case RetryDisposition.Throttled:
                    var date = (error as TranscriptionException)?.RetryNotBefore;
                    SaveWait(meta, folder, date.HasValue ? "retry_after" : "rate_limit", date, (error as TranscriptionException)?.Detail);
                    return RetryOutcome.Failed;
                case RetryDisposition.AccountWall wall:
                    SaveWait(meta, folder, wall.Code, detail: wall.Error.Detail);
                    DrainBlocked?.Invoke(this, new RetryBlockedEventArgs(wall.Error));
                    return RetryOutcome.Blocked;
                case RetryDisposition.ConfigWall config:
                    Fail(meta, folder, "model", config.Message);
                    return RetryOutcome.Failed;
                case RetryDisposition.Permanent permanent:
                    Fail(meta, folder, permanent.Code, permanent.Message);
                    return RetryOutcome.Failed;
                case RetryDisposition.Transient transient:
                    Fail(meta, folder, transient.Code, null);
                    return RetryOutcome.Failed;
                default:
                    throw new InvalidOperationException("Unknown retry disposition.");
            }
        }
    }

    // MARK: - Helpers

    /// <summary>
    /// Statuses only a running session holds. RecoveryScanner settles every one
    /// left over from an earlier process at launch, so in this process they
    /// mean "the coordinator (or the scanner) is on it".
    /// </summary>
    private static bool IsInFlightStatus(SessionStatus status) =>
        status is SessionStatus.Recording or SessionStatus.Recorded or SessionStatus.Transcribing;

    private bool IsInFlight(DictationRecord record)
    {
        if (ActiveSessionFolder() is { } active && PathKey.Same(active, record.Folder))
        {
            return true;
        }
        return SessionMetaFile.TryRead(record.Folder) is { } meta && IsInFlightStatus(meta.Status);
    }

    private async Task<SessionMeta> TranscribeAsync(
        SessionMeta meta, string folder, TranscriptionProvider provider, TranscriptionSelection? selection,
        CancellationToken cancellationToken, bool askedForAgain = false)
    {
        var pcm = FileLayout.AudioPcm(folder);
        var duration = meta.AudioDurationSeconds is double seconds
            ? TimeSpan.FromSeconds(seconds)
            : FileLayout.EstimatedDuration(pcm) ?? FallbackDuration;
        var context = new DictationContext(TargetProcessName: meta.TargetProcessName, TargetAppName: meta.TargetAppName)
        {
            Provider = provider,
            Selection = (selection is null || askedForAgain ? selection : meta.ForAutomaticRetry(selection))?.ForRecording(folder, meta.Id),
            WasAskedForAgain = askedForAgain,
        };
        cancellationToken.ThrowIfCancellationRequested();
        var result = await _transcription.TranscribeAsync(pcm, duration, context, cancellationToken).ConfigureAwait(false);
        cancellationToken.ThrowIfCancellationRequested();
        TranscriptionSucceeded?.Invoke(this, EventArgs.Empty);
        // Recovered, not awaiting a chip: the text was never put on the
        // clipboard, so nothing may promise "ready to paste".
        return meta with
        {
            RawTranscript = result.RawTranscript,
            CleanedTranscript = result.CleanedTranscript,
            ModelId = result.ModelId,
            RetryNotBefore = null,
            Status = SessionStatus.Recovered,
            ErrorCode = meta.TranscriptCode(result.IsPartial),
            ErrorMessage = null,
        };
    }

    /// <summary>Persists a successful transcription; false when the row was deleted mid-flight.</summary>
    private bool Finish(SessionMeta meta, string folder)
    {
        if (!_store.Persist(meta, folder))
        {
            return false;
        }
        _store.PurgeIfOwned(meta, folder, _audioRetentionDays());
        return true;
    }

    private void SaveWait(SessionMeta meta, string folder, string code, DateTimeOffset? retry = null, string? detail = null) =>
        _store.Persist(meta with
        {
            Status = SessionStatus.Failed, ErrorCode = code, ErrorMessage = detail,
            FirstRetryAt = null, LastRetryAt = _time.GetUtcNow(), RetryNotBefore = retry,
        }, folder);

    private void Fail(SessionMeta meta, string folder, string code, string? message) =>
        _store.Persist(meta with { Status = SessionStatus.Failed, ErrorCode = code, ErrorMessage = message }, folder);

    private void OnNetworkStatusChanged(object? sender, NetworkStatusChangedEventArgs e)
    {
        var was = (NetworkStatus)Interlocked.Exchange(ref _lastStatus, (int)e.Status);
        // Before Start(), the launch drain is still to come and covers
        // everything a network-restored drain would send.
        if (IsRestored(was, e.Status) && Volatile.Read(ref _started) == 1)
        {
            _logger.NetworkRestored();
            RequestDrain(DrainTrigger.NetworkRestored);
        }
    }

    /// <summary>
    /// A way out appeared: full internet access, or any usable link after none.
    /// The second matters behind VPNs and proxies, where Windows can report
    /// local access for good although the services answer (see
    /// NetworkReachability): waiting for "online" there never drained the queue.
    /// </summary>
    internal static bool IsRestored(NetworkStatus was, NetworkStatus now) =>
        now != was && now.IsUsable() && (was == NetworkStatus.Offline || now == NetworkStatus.Online);

    private void RunInBackground()
    {
        CancellationToken token;
        try
        {
            token = _lifetime.Token;
        }
        catch (ObjectDisposedException)
        {
            return;
        }
        _ = Task.Run(async () =>
        {
            try
            {
                await RunPendingAsync(token).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested)
            {
            }
            catch (ObjectDisposedException) when (token.IsCancellationRequested)
            {
            }
#pragma warning disable CA1031 // A background drain has no caller to rethrow to; it logs and the next signal retries.
            catch (Exception e)
#pragma warning restore CA1031
            {
                _logger.BackgroundDrainFailed(e);
            }
        }, CancellationToken.None);
    }

    private static TimeZoneInfo FindPacificTime()
    {
        foreach (var id in new[] { "America/Los_Angeles", "Pacific Standard Time" })
        {
            if (TimeZoneInfo.TryFindSystemTimeZoneById(id, out var zone))
            {
                return zone;
            }
        }
        // No tz database at all: Pacific Standard Time without DST is the
        // closest fixed rule, off by an hour for half the year at most.
        return TimeZoneInfo.CreateCustomTimeZone("Pacific", TimeSpan.FromHours(-8), "Pacific", "Pacific");
    }
}

/// <summary>A drain finished.</summary>
public sealed class RetryDrainedEventArgs(int recovered) : EventArgs
{
    /// <summary>How many dictations it recovered.</summary>
    public int Recovered { get; } = recovered;
}

/// <summary>A drain stopped at a wall (key, account or configuration) the user must fix.</summary>
public sealed class RetryBlockedEventArgs(TranscriptionException error) : EventArgs
{
    /// <summary>The failure that stopped it.</summary>
    public TranscriptionException Error { get; } = error;
}
