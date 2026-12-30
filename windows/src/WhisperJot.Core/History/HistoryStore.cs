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

using System.Globalization;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.History;

/// <summary>What <see cref="HistoryStore.Delete"/> did.</summary>
public enum HistoryDeletion
{
    /// <summary>The row is gone, and its folder when asked.</summary>
    Deleted,
    /// <summary>A file in the folder is open elsewhere; the row and the recording are both kept.</summary>
    InUse,
    /// <summary>The index refused the delete; the row shows until the next launch's reindex prunes it.</summary>
    RowLeft,
}

/// <summary>What <see cref="HistoryStore.PersistUnlessCorrected"/> did.</summary>
public enum RetryWrite
{
    /// <summary>The retry's result is saved.</summary>
    Persisted,
    /// <summary>The user corrected the row while the retry ran; their fix is kept and nothing was written.</summary>
    Corrected,
    /// <summary>The new words could not be saved to the recording folder.</summary>
    WriteFailed,
    /// <summary>The row was deleted while the retry ran; it stays deleted.</summary>
    Deleted,
}

/// <summary>Totals for the History header.</summary>
/// <param name="TotalWords">Words across every transcript.</param>
/// <param name="TotalDictations">Sessions with a transcript.</param>
/// <param name="AverageWordsPerMinute">Over sessions that have a duration; 0 until there are ten seconds of speech.</param>
public sealed record HistoryStats(int TotalWords, int TotalDictations, int AverageWordsPerMinute);

/// <summary>
/// The SQLite index over the session folders. The folders (meta.json) are the
/// source of truth and <see cref="Reindex"/> rebuilds the index from them, so
/// a failed index write is logged and never fails a dictation.
/// </summary>
/// <remarks>
/// Thread-safe: every call opens its own pooled connection, and SQLite in WAL
/// mode serialises the writes. The one in-process guard is the lock a user's
/// correction and a retry's result share (see <see cref="PersistUnlessCorrected"/>).
/// </remarks>
public sealed class HistoryStore
{
    /// <summary>Failure codes that clear on their own; every automatic drain retries them.</summary>
    public static readonly IReadOnlyList<string> TransientErrorCodes = ["network", "timeout", "rate_limit", "local_model"];

    // History is a library of words plus things needing attention, never an
    // event log. Visible: anything with a transcript; retryable failures and
    // queued items; long cancelled recordings (recoverable). In-flight statuses
    // are hidden: the live session would surface with Retry/Discard controls
    // that double-upload or destroy it mid-flight. Crash recovery reads them
    // through InterruptedRecords and settles every one at launch.
    private const string VisibleFilter = """
        (rawTranscript IS NOT NULL OR cleanedTranscript IS NOT NULL
         OR status IN ('failed','queuedForRetry')
         OR (status = 'cancelled' AND (durationSeconds >= 10 OR errorCode = 'cancel_pending')))
        AND status != 'silent'
        """;

    private const string Columns =
        "id, folder, startedAt, status, targetAppName, targetProcessName, durationSeconds, " +
        "rawTranscript, cleanedTranscript, errorCode, errorMessage, pipelineSeconds";

    /// <summary>Schema migrations by user_version. Append only; never edit a shipped step.</summary>
    private static readonly string[] Migrations =
    [
        """
        CREATE TABLE dictation (
            id TEXT PRIMARY KEY NOT NULL,
            folder TEXT NOT NULL,
            startedAt TEXT NOT NULL,
            status TEXT NOT NULL,
            targetAppName TEXT,
            targetProcessName TEXT,
            durationSeconds REAL,
            rawTranscript TEXT,
            cleanedTranscript TEXT,
            errorCode TEXT,
            errorMessage TEXT,
            pipelineSeconds REAL
        );
        CREATE INDEX dictation_startedAt ON dictation (startedAt);
        CREATE INDEX dictation_status ON dictation (status);
        """,
    ];

    private readonly DataFolderLock? _owner;
    private readonly string _connectionString;
    private readonly ILogger _logger;
    private readonly TimeProvider _time;
    private static readonly Lock CorrectionLock = new();

    /// <summary>
    /// Opens (creating if needed) the index at <see cref="FileLayout.HistoryDatabase"/>.
    /// A corrupt file is quarantined and rebuilt rather than disabling History
    /// and recovery for good.
    /// </summary>
    public HistoryStore(FileLayout layout, ILogger<HistoryStore>? logger = null, TimeProvider? time = null)
    {
        ArgumentNullException.ThrowIfNull(layout);
        Layout = layout;
        _owner = layout.Owner;
        _logger = (ILogger?)logger ?? NullLogger.Instance;
        Directory.CreateDirectory(layout.Root);
        _connectionString = new SqliteConnectionStringBuilder
        {
            DataSource = layout.HistoryDatabase,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Pooling = true,
        }.ToString();
        _time = time ?? TimeProvider.System;
        OpenOrRecreate(_time);
        Migrate();
    }

    /// <summary>Raised after any write, so an open History view refreshes without polling.</summary>
    public event EventHandler? Changed;

    /// <summary>Where the sessions live.</summary>
    public FileLayout Layout { get; }

    // MARK: - Writes

    /// <summary>
    /// Writes meta.json and indexes it, unless the session folder is gone.
    /// Background paths (retry drain, crash recovery) finish long after they
    /// started; if the user deleted the row meanwhile, indexing would re-insert
    /// it as a ghost row with no audio and no meta behind it.
    /// </summary>
    /// <returns>False when the folder is missing or ownership has ended.</returns>
    public bool Persist(SessionMeta meta, string folder) => Persist(meta, folder, requireFile: false);

    private bool WhileOwned(Func<bool> commit) => _owner?.WhileHeld(commit) ?? commit();

    internal void PurgeIfOwned(SessionMeta meta, string folder, int days) =>
        WhileOwned(() =>
        {
            RetentionPolicy.PurgeAudioIfNeverKeep(meta, folder, days, _logger);
            return true;
        });

    private bool Persist(SessionMeta meta, string folder, bool requireFile) =>
        WhileOwned(() => PersistOwned(meta, folder, requireFile));

    private bool PersistOwned(SessionMeta meta, string folder, bool requireFile)
    {
        ArgumentNullException.ThrowIfNull(meta);
        if (!Directory.Exists(folder))
        {
            _logger.DeletedMidFlight(meta.Id);
            return false;
        }
        try
        {
            SessionMetaFile.Write(meta, folder);
        }
        catch (DirectoryNotFoundException)
        {
            _logger.DeletedMidFlight(meta.Id);
            return false;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // A first transcript may have no other copy. A correction must
            // survive reindex before we tell the editor it was saved.
            _logger.MetaWriteFailed(meta.Id, e);
            if (requireFile)
            {
                return false;
            }
        }
        return IndexIfPresent(meta, folder);
    }

    /// <summary>
    /// The user's own correction of a transcript. meta.json is the source of
    /// truth, so the fix goes there first; the raw transcript is kept as the
    /// model produced it.
    /// </summary>
    public bool UpdateTranscript(DictationRecord record, string text) => SaveCorrection(record, text).Saved;

    /// <summary>
    /// Compare and save under the same guard as Retry. On conflict the editor
    /// can ask to replace that exact version, then compare again on confirmation.
    /// A refusal without a conflict leaves the draft available for another try.
    /// </summary>
    public (bool Saved, DictationRecord? Conflict) SaveCorrection(DictationRecord record, string text)
    {
        ArgumentNullException.ThrowIfNull(record);
        return WithCurrentMeta<(bool, DictationRecord?)>(record.Folder, meta =>
        {
            if (meta is null || DictationRecord.RecordId(meta.Id) != record.Id
                || Find(record.Id) is not { } indexed || indexed.Folder != record.Folder)
            {
                _logger.CorrectionWithoutMeta(record.Id);
                return (false, null);
            }
            meta = WithIndexedTranscript(meta, indexed);
            var current = DictationRecord.From(meta, record.Folder);
            if (current.DisplayText != record.DisplayText || current.RawTranscript != record.RawTranscript)
            {
                return (false, current);
            }
            var corrected = meta with { CleanedTranscript = text, CorrectionId = Guid.NewGuid() };
            return (Persist(corrected, record.Folder, requireFile: true), null);
        });
    }

    // A refused first write can leave SQLite holding the only transcript.
    // Keep its partial flag with the words so retention cannot purge their audio.
    internal SessionMeta ReconcileTranscript(SessionMeta meta, string folder)
    {
        if (meta.RawTranscript is null && Find(DictationRecord.RecordId(meta.Id)) is { } indexed
            && PathKey.Same(indexed.Folder, folder))
        {
            return WithIndexedTranscript(meta, indexed);
        }
        return meta;
    }

    private static SessionMeta WithIndexedTranscript(SessionMeta meta, DictationRecord indexed) =>
        meta.RawTranscript is null && indexed.RawTranscript is not null
            ? meta with
            {
                RawTranscript = indexed.RawTranscript, CleanedTranscript = indexed.CleanedTranscript,
                Status = indexed.Status, ErrorCode = indexed.ErrorCode, ErrorMessage = indexed.ErrorMessage,
                PipelineSeconds = indexed.PipelineSeconds,
            }
            : meta;

    // Insertion, manual Retry and corrections all finish on different threads.
    // Keep the read, file replacement and index notification together.
    internal static T WithCurrentMeta<T>(string folder, Func<SessionMeta?, T> save)
    {
        lock (CorrectionLock)
        {
            return save(SessionMetaFile.TryRead(folder));
        }
    }

    /// <summary>
    /// Saves a retry's result unless the user corrected the row while it ran:
    /// their fix is newer and deliberate, so it beats a second opinion asked
    /// for before it. The check and the write hold the lock
    /// <see cref="UpdateTranscript"/> does, because the retry finishes on a
    /// pool thread and a fix is saved from another; checking first and writing
    /// after left a gap a fix could land in and be overwritten.
    /// </summary>
    /// <param name="meta">The row with the retry's result applied.</param>
    /// <param name="cleanedBefore">The cleaned transcript the retry started from.</param>
    /// <param name="folder">The session folder.</param>
    public RetryWrite PersistUnlessCorrected(SessionMeta meta, string? cleanedBefore, string folder)
    {
        ArgumentNullException.ThrowIfNull(meta);
        return WithCurrentMeta(folder, current =>
        {
            if (current is null)
            {
                return Directory.Exists(folder) ? RetryWrite.WriteFailed : RetryWrite.Deleted;
            }
            if (current.Id != meta.Id)
            {
                return RetryWrite.Deleted;
            }
            current = ReconcileTranscript(current, folder);
            if (current.CorrectionId != meta.CorrectionId
                || !string.Equals(current.CleanedTranscript, cleanedBefore, StringComparison.Ordinal))
            {
                return RetryWrite.Corrected;
            }
            // A manual replacement must survive reindex even when the file
            // still contains older words. Only first results can rely on RepairMeta.
            return Persist(meta, folder, requireFile: true) ? RetryWrite.Persisted
                : Directory.Exists(folder) ? RetryWrite.WriteFailed : RetryWrite.Deleted;
        });
    }

    /// <summary>Mirrors a file write unless deletion got there first.</summary>
    public bool IndexIfPresent(SessionMeta meta, string folder)
    {
        ArgumentNullException.ThrowIfNull(meta);
        var deleted = false;
        // A delete moves the folder first, then takes this same writer. It
        // either wins before the check or drops our row after the commit.
        var indexed = Execute(nameof(IndexIfPresent), connection =>
        {
            using var transaction = BeginWrite(connection);
            deleted = !Directory.Exists(folder);
            if (!deleted)
            {
                UpsertRow(connection, transaction, DictationRecord.From(meta, folder));
            }
            transaction.Commit();
        });
        if (indexed && !deleted)
        {
            Changed?.Invoke(this, EventArgs.Empty);
        }
        return indexed && !deleted;
    }

    /// <summary>Indexes <paramref name="meta"/> without touching meta.json.</summary>
    public void Upsert(SessionMeta meta, string folder)
    {
        ArgumentNullException.ThrowIfNull(meta);
        if (Execute(nameof(Upsert), connection => UpsertRow(connection, null, DictationRecord.From(meta, folder))))
        {
            Changed?.Invoke(this, EventArgs.Empty);
        }
    }

    /// <summary>Removes a row, and its folder when <paramref name="removeFolder"/>.</summary>
    /// <returns>
    /// <see cref="HistoryDeletion.InUse"/> when the folder would not go (a file
    /// in it is open): the row is then kept, because a row removed over a
    /// folder that stayed comes back at the next launch with the recording the
    /// user asked to have removed.
    /// </returns>
    public HistoryDeletion Delete(string id, bool removeFolder)
    {
        if (removeFolder && Find(id) is { } record && !RemoveFolder(record.Folder))
        {
            return HistoryDeletion.InUse;
        }
        var ok = Execute(nameof(Delete), connection =>
        {
            using var command = connection.CreateCommand();
            command.CommandText = "DELETE FROM dictation WHERE id = $id";
            command.Parameters.AddWithValue("$id", id);
            command.ExecuteNonQuery();
        });
        if (!ok)
        {
            return HistoryDeletion.RowLeft;
        }
        Changed?.Invoke(this, EventArgs.Empty);
        return HistoryDeletion.Deleted;
    }

    /// <summary>
    /// Clears History. With <paramref name="removeFolders"/> the recordings
    /// directory itself is swept, not the visible rows: the visibility filter
    /// hides cancelled sessions whose audio would otherwise survive. The live
    /// session's folder is spared.
    /// </summary>
    /// <returns>How many folders would not go; their rows are kept (see <see cref="HistoryDeletion.InUse"/>).</returns>
    public int DeleteAll(bool removeFolders, string? sparingFolder = null)
    {
        var stayed = 0;
        if (removeFolders)
        {
            foreach (var folder in SessionFolders())
            {
                if (sparingFolder is not null && PathKey.Same(folder, sparingFolder))
                {
                    continue;
                }
                if (!RemoveFolder(folder))
                {
                    stayed++;
                }
            }
        }
        if (Execute(nameof(DeleteAll), connection =>
        {
            using var transaction = BeginWrite(connection);
            foreach (var record in ReadRows(connection, transaction, $"SELECT {Columns} FROM dictation", []))
            {
                if (removeFolders && Directory.Exists(record.Folder)
                    && (sparingFolder is null || !PathKey.Same(record.Folder, sparingFolder)))
                {
                    continue;
                }
                DeleteRow(connection, transaction, record.Id);
            }
            transaction.Commit();
        }))
        {
            Changed?.Invoke(this, EventArgs.Empty);
        }
        return stayed;
    }

    /// <summary>
    /// Rebuilds the index from the folders on disk (launch reconciliation).
    /// Rows whose folders vanished are pruned from the unfiltered table, never
    /// shown as ghosts: hidden rows (silent, short cancels) would otherwise
    /// linger forever after an external cleanup.
    /// </summary>
    /// <remarks>
    /// Each folder is read and written inside its own write transaction, taken
    /// before meta.json is read, so a session that finishes during the scan
    /// waits for that one folder and lands after it: the scan cannot write back
    /// what it read before the session finished. One transaction per folder
    /// keeps that wait to a single file read, not the whole launch scan.
    /// </remarks>
    public void Reindex()
    {
        SweepRemovedFolders();
        var ok = true;
        foreach (var folder in SessionFolders())
        {
            ok &= Execute(nameof(Reindex), connection =>
            {
                using var transaction = BeginWrite(connection);
                ReindexFolder(connection, transaction, folder);
                transaction.Commit();
            });
        }
        var pruned = 0;
        ok &= Execute(nameof(Reindex), connection =>
        {
            using var transaction = BeginWrite(connection);
            foreach (var record in ReadRows(connection, transaction, $"SELECT {Columns} FROM dictation", []))
            {
                if (Directory.Exists(record.Folder))
                {
                    continue;
                }
                DeleteRow(connection, transaction, record.Id);
                pruned++;
            }
            transaction.Commit();
        });
        if (pruned > 0)
        {
            _logger.ReindexPruned(pruned);
        }
        if (ok)
        {
            Changed?.Invoke(this, EventArgs.Empty);
        }
    }

    private void ReindexFolder(SqliteConnection connection, SqliteTransaction transaction, string folder)
    {
        var (meta, failure) = SessionMetaFile.Read(folder);
        meta ??= Salvage(folder, failure, connection, transaction);
        if (meta is null)
        {
            return;
        }
        if (meta.RunId == SessionMeta.CurrentRunId && meta.ErrorCode == "cancel_pending")
        {
            // Stop still owns the keep/discard decision.
            return;
        }
        if (meta is { Status: SessionStatus.Cancelled, ErrorCode: SessionMetaFile.DiscardedCode })
        {
            // A discard that could not finish at the time.
            if (RemoveFolder(folder))
            {
                DeleteRow(connection, transaction, DictationRecord.RecordId(meta.Id));
            }
            return;
        }
        var record = DictationRecord.From(meta, folder);
        var indexed = ReadRows(connection, transaction, $"SELECT {Columns} FROM dictation WHERE id = $id", [("$id", record.Id)])
            .FirstOrDefault();
        if (indexed is { RawTranscript: not null } && record.RawTranscript is null)
        {
            RepairMeta(meta, indexed, folder);
            return;
        }
        UpsertRow(connection, transaction, record);
    }

    /// <summary>
    /// The session's final meta.json write was refused but its index write
    /// landed, so the index holds the only copy of the words. They go back into
    /// meta.json, the source of truth: until they do, a rebuilt index would
    /// lose them and "never keep audio" could never purge the recording.
    /// </summary>
    private void RepairMeta(SessionMeta meta, DictationRecord indexed, string folder)
    {
        var repaired = WithIndexedTranscript(meta, indexed);
        try
        {
            SessionMetaFile.Write(repaired, folder);
            _logger.MetaRepairedFromIndex(indexed.Id);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // The index row is left as it is, so the next reindex tries again.
            _logger.MetaWriteFailed(meta.Id, e);
        }
    }

    /// <summary>
    /// A write transaction that takes SQLite's write lock at BEGIN (BEGIN
    /// IMMEDIATE), so reads inside it see nothing another writer can change
    /// before the commit.
    /// </summary>
    /// <remarks>
    /// Microsoft.Data.Sqlite 10.0.13's API docs (checked 2026-11-11):
    /// <c>BeginTransaction(deferred)</c>, where <c>deferred: true</c> defers the
    /// lock until a command needs it. Pinned by a test, since a deferred
    /// transaction would reopen the reindex race without failing anything.
    /// </remarks>
    internal static SqliteTransaction BeginWrite(SqliteConnection connection) => connection.BeginTransaction(deferred: false);

    /// <summary>
    /// A session folder whose meta.json is missing or will not decode, but which
    /// still holds audio.
    /// <para>
    /// This used to be skipped silently, and that was the one hole in
    /// never-lose-words that nothing anywhere reported: with no readable meta the
    /// folder was invisible to History, to crash recovery, to the retry queue and
    /// to retention — a recording on disk the app could neither show, transcribe,
    /// retry nor delete. The words are recoverable from the audio alone, so a
    /// minimal row is synthesized and written back; the user sees a failed
    /// dictation with a working Retry instead of nothing at all.
    /// </para>
    /// </summary>
    private SessionMeta? Salvage(string folder, MetaReadFailure? failure, SqliteConnection connection, SqliteTransaction transaction)
    {
        if (failure is { MayReplaceFile: false })
        {
            // The bytes are still on disk and may be the user's transcript.
            // Replacing them would be the data loss this method exists to
            // prevent, and synthesizing a row without writing would give the
            // session a derived id the real meta.json does not share — two rows
            // for one recording once the file reads again. So: leave it
            // entirely, and say so, because the session stays invisible until a
            // later reindex finds it readable.
            _logger.MetaLeftUntouched(Path.GetFileName(folder), failure switch
            {
                MetaReadFailure.Unreadable unreadable => unreadable.Reason,
                MetaReadFailure.Unrecognized unrecognized => unrecognized.Reason,
                _ => failure.ToString(),
            });
            return null;
        }
        var audio = FileLayout.AudioPcm(folder);
        if (!File.Exists(audio))
        {
            // No meta and no audio: there is nothing here to lose. An empty folder
            // from an interrupted key-down, or something that was never a session.
            if (failure is MetaReadFailure.Corrupt corrupt)
            {
                _logger.SalvageFoundNoAudio(Path.GetFileName(folder), corrupt.Reason);
            }
            return null;
        }
        var meta = SessionMetaFile.Salvaged(folder, audio, _time);
        // Keep the existing identity and any surviving words, never the old queue membership.
        var existing = ReadRows(connection, transaction, $"SELECT {Columns} FROM dictation WHERE folder = $folder",
            [("$folder", folder)]).FirstOrDefault();
        if (existing is not null && Guid.TryParse(existing.Id, out var id))
        {
            meta = meta with
            {
                Id = id,
                RawTranscript = existing.RawTranscript,
                CleanedTranscript = existing.CleanedTranscript,
                ErrorCode = existing.IsPartial ? SessionMeta.PartialTranscriptCode : meta.ErrorCode,
            };
        }
        _logger.SalvagingSession(Path.GetFileName(folder), meta.Id);
        // Written back so the next reindex reads a real meta rather than
        // salvaging again; the id is derived from the folder name, so even if this
        // write fails the row stays the same row.
        try
        {
            SessionMetaFile.Write(meta, folder);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            _logger.MetaWriteFailed(meta.Id, e);
        }
        return meta;
    }

    // MARK: - Reads

    /// <summary>
    /// The visible rows, newest first, optionally filtered by text in either
    /// transcript or the app name.
    /// </summary>
    public IReadOnlyList<DictationRecord> Records(string? query = null, int limit = 500)
    {
        var parameters = new List<(string, object)> { ("$limit", limit) };
        var sql = $"SELECT {Columns} FROM dictation WHERE {VisibleFilter}";
        if (!string.IsNullOrWhiteSpace(query))
        {
            // Escape LIKE wildcards so "100%" finds "100%".
            var escaped = query.Replace("\\", "\\\\", StringComparison.Ordinal)
                .Replace("%", "\\%", StringComparison.Ordinal)
                .Replace("_", "\\_", StringComparison.Ordinal);
            sql += " AND (rawTranscript LIKE $pattern ESCAPE '\\' OR cleanedTranscript LIKE $pattern ESCAPE '\\'"
                + " OR targetAppName LIKE $pattern ESCAPE '\\')";
            parameters.Add(("$pattern", $"%{escaped}%"));
        }
        sql += " ORDER BY startedAt DESC LIMIT $limit";
        return Query(nameof(Records), sql, parameters);
    }

    /// <summary>The row for <paramref name="id"/>, visible or not.</summary>
    public DictationRecord? Find(string id)
    {
        DictationRecord? found = null;
        Execute(nameof(Find), connection => found = FindRow(connection, id));
        return found;
    }

    /// <summary>
    /// Sessions the retry queue should drain: queued rows plus failed rows
    /// whose error code is in <paramref name="failedCodes"/> (the drain's
    /// trigger decides which walls may have lifted). Older crash interruptions
    /// (queued, code "recovered") are left out on purpose: they wait for a
    /// manual Retry, so a launch never silently uploads half-forgotten recordings.
    /// Oldest first.
    /// </summary>
    public IReadOnlyList<DictationRecord> RetryableRecords(IEnumerable<string>? failedCodes = null)
    {
        var codes = (failedCodes ?? TransientErrorCodes).Distinct(StringComparer.Ordinal).ToList();
        var parameters = new List<(string, object)>
        {
            ("$queued", SessionStatus.QueuedForRetry.StableId()),
            ("$recovered", "recovered"),
        };
        var sql = $"SELECT {Columns} FROM dictation WHERE (status = $queued AND IFNULL(errorCode, '') != $recovered)";
        if (codes.Count > 0)
        {
            var names = codes.Select((_, i) => $"$code{i}").ToList();
            sql += $" OR (status = $failed AND errorCode IN ({string.Join(", ", names)}))";
            parameters.Add(("$failed", SessionStatus.Failed.StableId()));
            parameters.AddRange(codes.Select((code, i) => ($"$code{i}", (object)code)));
        }
        sql += " ORDER BY startedAt ASC";
        return Query(nameof(RetryableRecords), sql, parameters);
    }

    /// <summary>Non-terminal sessions, newest first: found at launch, they mean the app died mid-flight.</summary>
    public IReadOnlyList<DictationRecord> InterruptedRecords() => Query(
        nameof(InterruptedRecords),
        $"SELECT {Columns} FROM dictation WHERE status IN ($a, $b, $c) ORDER BY startedAt DESC",
        [
            ("$a", SessionStatus.Recording.StableId()),
            ("$b", SessionStatus.Recorded.StableId()),
            ("$c", SessionStatus.Transcribing.StableId()),
        ]);

    /// <summary>Word and dictation totals.</summary>
    public HistoryStats Stats()
    {
        var rows = new List<(string Text, double? Duration)>();
        Execute(nameof(Stats), connection =>
        {
            using var command = connection.CreateCommand();
            command.CommandText = "SELECT cleanedTranscript, durationSeconds FROM dictation WHERE cleanedTranscript IS NOT NULL";
            using var reader = command.ExecuteReader();
            while (reader.Read())
            {
                rows.Add((reader.GetString(0), reader.IsDBNull(1) ? null : reader.GetDouble(1)));
            }
        });
        int words = 0, timedWords = 0;
        double speech = 0;
        foreach (var (text, duration) in rows)
        {
            // Whitespace-aware split: newlines count too.
            var count = text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length;
            words += count;
            if (duration is > 0)
            {
                timedWords += count;
                speech += duration.Value;
            }
        }
        var wpm = speech > 10 ? (int)(timedWords / (speech / 60)) : 0;
        return new HistoryStats(words, rows.Count, wpm);
    }

    /// <summary>Every row id, visibility filter bypassed. Test-only observability.</summary>
    internal IReadOnlyList<string> AllIdsForTesting() =>
        Query(nameof(AllIdsForTesting), $"SELECT {Columns} FROM dictation ORDER BY startedAt", []).Select(r => r.Id).ToList();

    // MARK: - Plumbing

    private string[] SessionFolders()
    {
        try
        {
            return Directory.Exists(Layout.RecordingsRoot) ? Directory.GetDirectories(Layout.RecordingsRoot) : [];
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            _logger.IndexOperationFailed(nameof(SessionFolders), e);
            return [];
        }
    }

    /// <summary>
    /// Takes a session folder out of the recordings in one step, then deletes it.
    /// A recursive delete that fails half-way leaves a folder with some files
    /// gone (the audio but not meta.json, or the reverse) that the next reindex
    /// would show again; a rename either happens or does not. What the delete
    /// leaves behind is outside the recordings and swept at the next reindex.
    /// </summary>
    /// <returns>False when the folder is still among the recordings.</returns>
    private bool RemoveFolder(string folder)
    {
        if (!Directory.Exists(folder))
        {
            return true;
        }
        var removed = Path.Combine(Layout.RemovedRoot, $"{Path.GetFileName(folder)}-{Guid.NewGuid():N}");
        try
        {
            Directory.CreateDirectory(Layout.RemovedRoot);
            Directory.Move(folder, removed);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            _logger.RemoveFailed(Path.GetFileName(folder), e);
            return false;
        }
        TryDeleteDirectory(removed);
        return true;
    }

    private void SweepRemovedFolders()
    {
        string[] leftovers;
        try
        {
            leftovers = Directory.Exists(Layout.RemovedRoot) ? Directory.GetDirectories(Layout.RemovedRoot) : [];
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Only already-removed folders live here; the next launch tries again.
            _logger.IndexOperationFailed(nameof(SweepRemovedFolders), e);
            return;
        }
        foreach (var folder in leftovers)
        {
            TryDeleteDirectory(folder);
        }
    }

    private void TryDeleteDirectory(string folder)
    {
        try
        {
            Directory.Delete(folder, recursive: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            _logger.RemoveFailed(Path.GetFileName(folder), e);
        }
    }

    private static void DeleteRow(SqliteConnection connection, SqliteTransaction transaction, string id)
    {
        using var delete = connection.CreateCommand();
        delete.Transaction = transaction;
        delete.CommandText = "DELETE FROM dictation WHERE id = $id";
        delete.Parameters.AddWithValue("$id", id);
        delete.ExecuteNonQuery();
    }

    private SqliteConnection Open()
    {
        var connection = new SqliteConnection(_connectionString);
        try
        {
            connection.Open();
            // The folders are the source of truth and Reindex rebuilds from them,
            // so a rollback journal's per-write fsync buys nothing but stalls.
            using var pragma = connection.CreateCommand();
            pragma.CommandText = "PRAGMA synchronous = NORMAL";
            pragma.ExecuteNonQuery();
            return connection;
        }
        catch
        {
            // A corrupt file can fail here, after the file is open. Windows will
            // not move a file that is still open, so the quarantine needs it closed.
            connection.Dispose();
            throw;
        }
    }

    /// <summary>
    /// Opens the index, setting aside only a file SQLite says is damaged.
    /// Busy, read-only, full-disk and I/O errors say nothing about the file, so
    /// it is left where it is: every operation then fails and logs, and History
    /// is empty for this run rather than the app failing to start.
    /// </summary>
    private void OpenOrRecreate(TimeProvider time)
    {
        try
        {
            Probe();
            return;
        }
        catch (SqliteException e) when (IsDamaged(e))
        {
            SetAside("corrupt", time, e);
        }
        catch (SqliteException e)
        {
            _logger.IndexUnavailable(e);
        }
    }

    /// <summary>
    /// Brings the schema up to this build's. A file from a newer build has a
    /// schema this one cannot read, and the index is only a cache of the
    /// session folders, so it is set aside and rebuilt by the next reindex.
    /// </summary>
    private void Migrate()
    {
        try
        {
            if (SchemaVersion() > Migrations.Length)
            {
                _logger.IndexFromNewerBuild(Migrations.Length);
                SetAside("newer", _time, null);
            }
            ApplyMigrations();
        }
        catch (SqliteException e)
        {
            _logger.IndexUnavailable(e);
        }
    }

    // SQLITE_CORRUPT and SQLITE_NOTADB; the low byte is the primary code.
    private static bool IsDamaged(SqliteException e) => (e.SqliteErrorCode & 0xFF) is 11 or 26;

    private void SetAside(string reason, TimeProvider time, SqliteException? cause)
    {
        SqliteConnection.ClearAllPools();
        var database = Layout.HistoryDatabase;
        var aside = Path.ChangeExtension(database,
            $"{reason}-{time.GetUtcNow().ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture)}.sqlite");
        try
        {
            File.Move(database, aside, overwrite: true);
            foreach (var sidecar in new[] { database + "-wal", database + "-shm" })
            {
                File.Delete(sidecar);
            }
            _logger.IndexQuarantined(Path.GetFileName(aside), cause);
            Probe();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or SqliteException)
        {
            _logger.IndexUnavailable(e);
        }
    }

    /// <summary>Opens the file and reads it, so corruption surfaces here rather than at the first query.</summary>
    private void Probe()
    {
        using var connection = Open();
        using var command = connection.CreateCommand();
        command.CommandText = "PRAGMA journal_mode = WAL; PRAGMA schema_version;";
        command.ExecuteScalar();
    }

    private int SchemaVersion()
    {
        using var connection = Open();
        using var read = connection.CreateCommand();
        read.CommandText = "PRAGMA user_version";
        return Convert.ToInt32(read.ExecuteScalar(), CultureInfo.InvariantCulture);
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Security", "CA2100:Review SQL queries for security vulnerabilities",
        Justification = "Migrations are constants; the version is an int this method computes.")]
    private void ApplyMigrations()
    {
        using var connection = Open();
        for (var step = SchemaVersion(); step < Migrations.Length; step++)
        {
            using var transaction = connection.BeginTransaction();
            using var migrate = connection.CreateCommand();
            migrate.Transaction = transaction;
            migrate.CommandText = Migrations[step] + $"\nPRAGMA user_version = {step + 1};";
            migrate.ExecuteNonQuery();
            transaction.Commit();
        }
    }

    private bool Execute(string operation, Action<SqliteConnection> body)
    {
        try
        {
            using var connection = Open();
            body(connection);
            return true;
        }
        catch (SqliteException e)
        {
            _logger.IndexOperationFailed(operation, e);
            return false;
        }
    }

    private List<DictationRecord> Query(string operation, string sql, IReadOnlyList<(string Name, object Value)> parameters)
    {
        var rows = new List<DictationRecord>();
        Execute(operation, connection => rows.AddRange(ReadRows(connection, null, sql, parameters)));
        return rows;
    }

    private static DictationRecord? FindRow(SqliteConnection connection, string id) =>
        ReadRows(connection, null, $"SELECT {Columns} FROM dictation WHERE id = $id", [("$id", id)]).FirstOrDefault();

    /// <summary>SQLite parameters take DBNull, not null, for a missing value.</summary>
    private static object OrDbNull(object? value) => value ?? DBNull.Value;

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Security", "CA2100:Review SQL queries for security vulnerabilities",
        Justification = "Every caller passes constant SQL; values travel only as parameters.")]
    private static List<DictationRecord> ReadRows(
        SqliteConnection connection, SqliteTransaction? transaction, string sql,
        IReadOnlyList<(string Name, object Value)> parameters)
    {
        using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = sql;
        foreach (var (name, value) in parameters)
        {
            command.Parameters.AddWithValue(name, value);
        }
        using var reader = command.ExecuteReader();
        var rows = new List<DictationRecord>();
        while (reader.Read())
        {
            rows.Add(new DictationRecord(
                Id: reader.GetString(0),
                Folder: reader.GetString(1),
                StartedAt: DateTimeOffset.Parse(reader.GetString(2), CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind),
                // A status from a newer build reads as failed: visible, with a
                // manual Retry, which is the safe direction for the words.
                Status: SessionStatusIds.TryParse(reader.GetString(3), out var status) ? status : SessionStatus.Failed,
                TargetAppName: NullableString(reader, 4),
                TargetProcessName: NullableString(reader, 5),
                DurationSeconds: NullableDouble(reader, 6),
                RawTranscript: NullableString(reader, 7),
                CleanedTranscript: NullableString(reader, 8),
                ErrorCode: NullableString(reader, 9),
                ErrorMessage: NullableString(reader, 10),
                PipelineSeconds: NullableDouble(reader, 11)));
        }
        return rows;
    }

    private static void UpsertRow(SqliteConnection connection, SqliteTransaction? transaction, DictationRecord record)
    {
        using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = $"""
            INSERT INTO dictation ({Columns})
            VALUES ($id, $folder, $startedAt, $status, $targetAppName, $targetProcessName, $durationSeconds,
                    $rawTranscript, $cleanedTranscript, $errorCode, $errorMessage, $pipelineSeconds)
            ON CONFLICT(id) DO UPDATE SET
                folder = excluded.folder, startedAt = excluded.startedAt, status = excluded.status,
                targetAppName = excluded.targetAppName, targetProcessName = excluded.targetProcessName,
                durationSeconds = excluded.durationSeconds, rawTranscript = excluded.rawTranscript,
                cleanedTranscript = excluded.cleanedTranscript, errorCode = excluded.errorCode,
                errorMessage = excluded.errorMessage, pipelineSeconds = excluded.pipelineSeconds
            """;
        command.Parameters.AddWithValue("$id", record.Id);
        command.Parameters.AddWithValue("$folder", record.Folder);
        // UTC round-trip format: fixed width, so text order is time order.
        command.Parameters.AddWithValue("$startedAt", record.StartedAt.UtcDateTime.ToString("O", CultureInfo.InvariantCulture));
        command.Parameters.AddWithValue("$status", record.Status.StableId());
        command.Parameters.AddWithValue("$targetAppName", OrDbNull(record.TargetAppName));
        command.Parameters.AddWithValue("$targetProcessName", OrDbNull(record.TargetProcessName));
        command.Parameters.AddWithValue("$durationSeconds", OrDbNull(record.DurationSeconds));
        command.Parameters.AddWithValue("$rawTranscript", OrDbNull(record.RawTranscript));
        command.Parameters.AddWithValue("$cleanedTranscript", OrDbNull(record.CleanedTranscript));
        command.Parameters.AddWithValue("$errorCode", OrDbNull(record.ErrorCode));
        command.Parameters.AddWithValue("$errorMessage", OrDbNull(record.ErrorMessage));
        command.Parameters.AddWithValue("$pipelineSeconds", OrDbNull(record.PipelineSeconds));
        command.ExecuteNonQuery();
    }

    private static string? NullableString(SqliteDataReader reader, int ordinal) =>
        reader.IsDBNull(ordinal) ? null : reader.GetString(ordinal);

    private static double? NullableDouble(SqliteDataReader reader, int ordinal) =>
        reader.IsDBNull(ordinal) ? null : reader.GetDouble(ordinal);
}

/// <summary>Folder identity as the file system sees it.</summary>
internal static class PathKey
{
    /// <summary>Whether two paths name the same folder (case-insensitively on Windows).</summary>
    public static bool Same(string a, string b) => string.Equals(
        Normalize(a), Normalize(b),
        OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);

    private static string Normalize(string path) =>
        Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
}
