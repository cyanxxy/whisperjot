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

namespace WhisperJot.Core.History;

/// <summary>
/// The History category's log lines. Session ids, statuses, error codes and
/// counts only: transcript text never appears here.
/// </summary>
internal static partial class HistoryLog
{
    [LoggerMessage(Level = LogLevel.Error, Message = "History index set aside as {Quarantine} and rebuilt")]
    public static partial void IndexQuarantined(this ILogger logger, string quarantine, Exception? error);

    [LoggerMessage(Level = LogLevel.Error, Message = "History index is unavailable for this run; the file was left as it is")]
    public static partial void IndexUnavailable(this ILogger logger, Exception error);

    [LoggerMessage(Level = LogLevel.Warning, Message = "History index was written by a newer build (this one knows schema {Known}); rebuilding it from the session folders")]
    public static partial void IndexFromNewerBuild(this ILogger logger, int known);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Reindex: meta.json for {RecordId} had lost its words; wrote them back from the index")]
    public static partial void MetaRepairedFromIndex(this ILogger logger, string recordId);

    [LoggerMessage(Level = LogLevel.Error, Message = "History index operation {Operation} failed")]
    public static partial void IndexOperationFailed(this ILogger logger, string operation, Exception error);

    [LoggerMessage(Level = LogLevel.Information, Message = "Session {SessionId} was deleted mid-flight; not re-indexing it")]
    public static partial void DeletedMidFlight(this ILogger logger, Guid sessionId);

    [LoggerMessage(Level = LogLevel.Error, Message = "meta.json write failed for {SessionId}")]
    public static partial void MetaWriteFailed(this ILogger logger, Guid sessionId, Exception error);

    [LoggerMessage(Level = LogLevel.Error, Message = "No readable meta.json for {RecordId}; the correction was not saved")]
    public static partial void CorrectionWithoutMeta(this ILogger logger, string recordId);

    [LoggerMessage(Level = LogLevel.Information, Message = "Reindex pruned {Count} orphaned row(s)")]
    public static partial void ReindexPruned(this ILogger logger, int count);

    [LoggerMessage(Level = LogLevel.Error, Message = "Reindex: salvaging {Folder} as {SessionId} — audio kept, row retryable")]
    public static partial void SalvagingSession(this ILogger logger, string folder, Guid sessionId);

    [LoggerMessage(Level = LogLevel.Error, Message = "Reindex: {Folder} has an undecodable meta.json ({Reason}) and no audio — nothing to recover")]
    public static partial void SalvageFoundNoAudio(this ILogger logger, string folder, string reason);

    [LoggerMessage(Level = LogLevel.Error, Message = "Reindex: {Folder} has a meta.json that could not be read ({Reason}) — left untouched, skipped this pass")]
    public static partial void MetaLeftUntouched(this ILogger logger, string folder, string reason);

    [LoggerMessage(Level = LogLevel.Error, Message = "Recovery: {Folder} is indexed but its meta will not read — left for manual Retry")]
    public static partial void IndexedMetaWillNotRead(this ILogger logger, string folder);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Could not remove {Path}")]
    public static partial void RemoveFailed(this ILogger logger, string path, Exception error);

    [LoggerMessage(Level = LogLevel.Information, Message = "Retention purged {Count} audio file(s) (policy {Days} days)")]
    public static partial void RetentionPurged(this ILogger logger, int count, int days);

    [LoggerMessage(Level = LogLevel.Information, Message = "Recovery found {Count} interrupted session(s)")]
    public static partial void InterruptedFound(this ILogger logger, int count);

    [LoggerMessage(Level = LogLevel.Information, Message = "Recovered session {RecordId}")]
    public static partial void Recovered(this ILogger logger, string recordId);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Recovery transcription failed: {Status}/{ErrorCode}")]
    public static partial void RecoveryFailed(this ILogger logger, SessionStatus status, string? errorCode, Exception error);

    [LoggerMessage(Level = LogLevel.Information, Message = "Retry drain paused: {Reason}")]
    public static partial void DrainPaused(this ILogger logger, string reason);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Retry drain blocked by {Kind}; keeping the queue intact")]
    public static partial void DrainBlocked(this ILogger logger, Transcription.TranscriptionErrorKind kind);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Retry gave {SessionId} a permanent failure ({ErrorCode})")]
    public static partial void PermanentFailure(this ILogger logger, Guid sessionId, string errorCode);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Retry giving up on {SessionId} after {Attempts} attempt(s) ({ErrorCode})")]
    public static partial void RetryExhausted(this ILogger logger, Guid sessionId, int attempts, string errorCode);

    [LoggerMessage(Level = LogLevel.Information, Message = "Manual re-transcription failed ({Disposition}); the original text is kept")]
    public static partial void ManualRetryKeptText(this ILogger logger, string disposition);

    [LoggerMessage(Level = LogLevel.Information, Message = "{SessionId} was corrected during its retry; keeping the correction")]
    public static partial void ManualRetryKeptCorrection(this ILogger logger, Guid sessionId);

    [LoggerMessage(Level = LogLevel.Information, Message = "Network restored; draining the retry queue")]
    public static partial void NetworkRestored(this ILogger logger);

    [LoggerMessage(Level = LogLevel.Error, Message = "A background retry drain failed")]
    public static partial void BackgroundDrainFailed(this ILogger logger, Exception error);
}
