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

using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.History;

/// <summary>
/// Settles sessions an earlier process left mid-flight (crash, kill, power
/// loss). Run once at launch, before the retry queue starts.
/// </summary>
public sealed class RecoveryScanner
{
    private static readonly TimeSpan FallbackDuration = TimeSpan.FromSeconds(60);

    private readonly HistoryStore _store;
    private readonly ITranscriptionService _transcription;
    private readonly DateTimeOffset _launchedAt;
    private readonly Func<int> _audioRetentionDays;
    private readonly Func<TranscriptionProvider> _currentProvider;
    private readonly ILogger _logger;

    /// <summary>Creates the scanner.</summary>
    /// <param name="store">The History index.</param>
    /// <param name="transcription">Transcribes the most recent interrupted session.</param>
    /// <param name="launchedAt">
    /// Sessions started after this belong to this process. The hotkey is armed
    /// before the scan runs, so a dictation begun in the first second after
    /// launch is "recording" in the index too; it is live, not interrupted.
    /// </param>
    /// <param name="audioRetentionDays">The retention setting.</param>
    /// <param name="currentProvider">The service chosen now, read per row.</param>
    /// <param name="logger">Logs ids and codes, never text.</param>
    public RecoveryScanner(
        HistoryStore store,
        ITranscriptionService transcription,
        DateTimeOffset launchedAt,
        Func<int> audioRetentionDays,
        Func<TranscriptionProvider> currentProvider,
        ILogger<RecoveryScanner>? logger = null)
    {
        ArgumentNullException.ThrowIfNull(store);
        ArgumentNullException.ThrowIfNull(transcription);
        ArgumentNullException.ThrowIfNull(audioRetentionDays);
        ArgumentNullException.ThrowIfNull(currentProvider);
        _store = store;
        _transcription = transcription;
        _launchedAt = launchedAt;
        _audioRetentionDays = audioRetentionDays;
        _currentProvider = currentProvider;
        _logger = (ILogger?)logger ?? NullLogger.Instance;
    }

    /// <summary>The most recent interrupted dictation's words are back in History (the UI says so).</summary>
    public event EventHandler<RecoveredDictationEventArgs>? RecoveredLastDictation;

    /// <summary>
    /// Reindexes from disk, then settles every interrupted session: words that
    /// exist are surfaced, the most recent recording is transcribed, and older
    /// ones wait for a manual Retry.
    /// </summary>
    public async Task ScanAndRecoverAsync(CancellationToken cancellationToken = default)
    {
        // The reindex walks every folder and decodes every meta.json: unbounded
        // as History grows, so it runs off the caller's thread.
        await Task.Run(_store.Reindex, cancellationToken).ConfigureAwait(false);
        var interrupted = _store.InterruptedRecords().Where(r => r.StartedAt < _launchedAt).ToList();
        if (interrupted.Count == 0)
        {
            return;
        }
        _logger.InterruptedFound(interrupted.Count);

        for (var index = 0; index < interrupted.Count; index++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var record = interrupted[index];
            var folder = record.Folder;
            if (SessionMetaFile.TryRead(folder) is not { } meta)
            {
                // The reindex salvages a folder whose meta cannot be read, so
                // reaching here means the repair write ALSO failed — worth a line,
                // because this row is now visible in History but not recoverable
                // from here.
                _logger.IndexedMetaWillNotRead(Path.GetFileName(folder));
                continue;
            }

            // The triage itself lives in RecoveryTriage, where shared/vectors
            // pins it against the macOS implementation: these rules decide
            // whether a user's words come back.
            var pcm = FileLayout.AudioPcm(folder);
            var provider = _currentProvider();
            switch (RecoveryTriage.Decide(
                hasTranscript: meta.RawTranscript is not null,
                hasAudio: File.Exists(pcm),
                isMostRecent: index == 0 && meta.MayGoTo(provider)))
            {
                case RecoveryDisposition.SurfaceStoredTranscript:
                {
                    // Crashed after the transcript was stored (mid-insertion):
                    // the text exists, so surface it without re-uploading.
                    var recovered = meta with { Status = SessionStatus.Recovered };
                    if (!_store.Persist(recovered, folder))
                    {
                        continue;
                    }
                    RetentionPolicy.PurgeAudioIfNeverKeep(recovered, folder, _audioRetentionDays(), _logger);
                    if (index == 0)
                    {
                        RecoveredLastDictation?.Invoke(this, new RecoveredDictationEventArgs(recovered.IsPartial));
                    }
                    continue;
                }

                case RecoveryDisposition.FailNoAudio:
                    _store.Persist(
                        meta with { Status = SessionStatus.Failed, ErrorCode = RecoveryTriage.NoAudioCode }, folder);
                    continue;

                case RecoveryDisposition.AutoTranscribe:
                    await RecoverMostRecentAsync(record, meta, folder, pcm, provider, cancellationToken).ConfigureAwait(false);
                    continue;

                default:
                {
                    // Older interruptions: keep the audio, mark for a manual
                    // retry (quota-respectful).
                    var (code, message) = RecoveryTriage.ManualRetryLabels(meta.ErrorCode, meta.ErrorMessage);
                    _store.Persist(
                        meta with { Status = SessionStatus.QueuedForRetry, ErrorCode = code, ErrorMessage = message },
                        folder);
                    continue;
                }
            }
        }
    }

    private async Task RecoverMostRecentAsync(
        DictationRecord record, SessionMeta meta, string folder, string pcm, TranscriptionProvider provider, CancellationToken cancellationToken)
    {
        try
        {
            // Crashed sessions never wrote a duration: estimate it from the file
            // so the network deadline scales properly.
            var duration = meta.AudioDurationSeconds is double seconds
                ? TimeSpan.FromSeconds(seconds)
                : FileLayout.EstimatedDuration(pcm) ?? FallbackDuration;
            var context = new DictationContext(TargetProcessName: meta.TargetProcessName, TargetAppName: meta.TargetAppName)
            {
                Provider = provider,
            };
            var result = await _transcription.TranscribeAsync(pcm, duration, context, cancellationToken).ConfigureAwait(false);
            // Text ready; the user decides in History. Never on the clipboard.
            var recovered = meta with
            {
                RawTranscript = result.RawTranscript,
                CleanedTranscript = result.CleanedTranscript,
                ModelId = result.ModelId,
                Status = SessionStatus.Recovered,
                ErrorCode = result.IsPartial ? SessionMeta.PartialTranscriptCode : meta.ErrorCode,
            };
            // Deleted while the upload ran (Delete All at launch): stay deleted.
            if (!_store.Persist(recovered, folder))
            {
                return;
            }
            RetentionPolicy.PurgeAudioIfNeverKeep(recovered, folder, _audioRetentionDays(), _logger);
            RecoveredLastDictation?.Invoke(this, new RecoveredDictationEventArgs(recovered.IsPartial));
            _logger.Recovered(record.Id);
        }
        catch (Exception error) when (!cancellationToken.IsCancellationRequested)
        {
            ClassifyFailure(error, meta, folder);
        }
    }

    /// <summary>
    /// The same classification as the retry drain. "Waiting for network" is
    /// only true for failures the network can fix: a rejected key, a spent
    /// quota, a bad model or unreadable audio must say so, or the row promises
    /// a retry that can never succeed.
    /// </summary>
    private void ClassifyFailure(Exception error, SessionMeta meta, string folder)
    {
        // The path state is unknown this early. It doesn't matter: offline and
        // transient both land in the queue, which tells them apart later.
        var settled = RetryDisposition.Classify(error, online: true) switch
        {
            RetryDisposition.Offline => meta with { Status = SessionStatus.QueuedForRetry, ErrorCode = "offline" },
            RetryDisposition.Transient transient => meta with { Status = SessionStatus.QueuedForRetry, ErrorCode = transient.Code },
            RetryDisposition.Throttled => meta with { Status = SessionStatus.QueuedForRetry, ErrorCode = "rate_limit" },
            // Failed with "auth"/"quota": re-sent on the next launch, key change
            // or (quota) new quota day, exactly when they can succeed.
            RetryDisposition.AccountWall wall => meta with { Status = SessionStatus.Failed, ErrorCode = wall.Code },
            RetryDisposition.ConfigWall config =>
                meta with { Status = SessionStatus.Failed, ErrorCode = "model", ErrorMessage = config.Message },
            RetryDisposition.Permanent permanent =>
                meta with { Status = SessionStatus.Failed, ErrorCode = permanent.Code, ErrorMessage = permanent.Message },
            _ => throw new InvalidOperationException("Unknown retry disposition."),
        };
        _store.Persist(settled, folder);
        _logger.RecoveryFailed(settled.Status, settled.ErrorCode, error);
    }
}

/// <summary>The dictation a crash interrupted came back.</summary>
/// <param name="isPartial">The model stopped before the end of the audio, so words may be missing.</param>
public sealed class RecoveredDictationEventArgs(bool isPartial) : EventArgs
{
    /// <summary>Whether words may be missing.</summary>
    public bool IsPartial { get; } = isPartial;
}
