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

using System.Text.Json;
using Microsoft.Data.Sqlite;
using WhisperJot.Core.History;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.Tests.History;

public sealed class HistoryStoreTests : RetryFixture
{
    private SessionMeta MakeSession(SessionStatus status, string? transcript, bool onDisk, string? code = null, double? duration = null)
    {
        var meta = new SessionMeta
        {
            Id = Guid.NewGuid(),
            StartedAt = Clock.GetUtcNow(),
            Status = status,
            RawTranscript = transcript,
            ErrorCode = code,
            AudioDurationSeconds = duration,
        };
        var folder = FolderOf(meta);
        if (onDisk)
        {
            Directory.CreateDirectory(folder);
            SessionMetaFile.Write(meta, folder);
        }
        Store.Upsert(meta, folder);
        Clock.Advance(TimeSpan.FromSeconds(1));
        return meta;
    }

    private string FolderOf(SessionMeta meta) => Path.Combine(Layout.RecordingsRoot, meta.Id.ToString("D"));

    private static string Id(SessionMeta meta) => DictationRecord.RecordId(meta.Id);

    [Fact]
    public void Reindex_prunes_invisible_orphans()
    {
        MakeSession(SessionStatus.Silent, null, onDisk: false);
        MakeSession(SessionStatus.Cancelled, null, onDisk: false);
        var keptVisible = MakeSession(SessionStatus.Inserted, "hello there", onDisk: true);
        var keptInvisible = MakeSession(SessionStatus.Silent, null, onDisk: true);

        Store.Reindex();

        Assert.Equal(new HashSet<string> { Id(keptVisible), Id(keptInvisible) }, Store.AllIdsForTesting().ToHashSet());
    }

    [Fact]
    public void Reindex_rebuilds_rows_from_the_folders()
    {
        var meta = new SessionMeta { Id = Guid.NewGuid(), StartedAt = Clock.GetUtcNow(), Status = SessionStatus.Inserted, RawTranscript = "from disk" };
        var folder = FolderOf(meta);
        Directory.CreateDirectory(folder);
        SessionMetaFile.Write(meta, folder);

        Store.Reindex();

        Assert.Equal("from disk", Assert.Single(Store.Records()).DisplayText);
    }

    /// <summary>
    /// The one hole in never-lose-words that nothing reported: with no readable
    /// meta the folder was invisible to History, crash recovery, retry and
    /// retention — a recording the app could neither show, transcribe, retry nor
    /// delete.
    /// </summary>
    [Theory]
    [InlineData("{ not json at all")]
    [InlineData(null)] // no meta.json at all
    public void Reindex_salvages_a_folder_whose_meta_is_gone_or_broken(string? metaContents)
    {
        var folder = Path.Combine(Layout.RecordingsRoot, "20261105-141320-DEADBEEF");
        Directory.CreateDirectory(folder);
        File.WriteAllBytes(FileLayout.AudioPcm(folder), new byte[32_000]); // one second
        if (metaContents is not null)
        {
            File.WriteAllText(FileLayout.MetaJson(folder), metaContents);
        }

        Store.Reindex();

        var record = Assert.Single(Store.Records());
        Assert.Equal("meta_unreadable", record.ErrorCode);
        // Written back, so the next reindex reads a real meta instead of salvaging again.
        var repaired = SessionMetaFile.TryRead(folder);
        Assert.NotNull(repaired);
        Assert.Equal(SessionStatus.Failed, repaired.Status);
        Assert.Equal(1, repaired.AudioDurationSeconds);
        // The start comes from the folder name, not from "now".
        Assert.Equal(2026, repaired.StartedAt.Year);
        Assert.Equal(11, repaired.StartedAt.Month);
    }

    /// <summary>
    /// Salvage runs on every reindex, so a fresh id each time would add a
    /// duplicate row whenever the repair write also failed.
    /// </summary>
    [Fact]
    public void Salvaging_the_same_folder_twice_is_the_same_row()
    {
        var folder = Path.Combine(Layout.RecordingsRoot, "20261105-141320-DEADBEEF");
        Directory.CreateDirectory(folder);
        File.WriteAllBytes(FileLayout.AudioPcm(folder), new byte[32_000]);
        File.WriteAllText(FileLayout.MetaJson(folder), "{ not json");

        Store.Reindex();
        var first = Assert.Single(Store.Records()).Id;
        File.WriteAllText(FileLayout.MetaJson(folder), "{ not json"); // break it again
        Store.Reindex();

        Assert.Equal(first, Assert.Single(Store.Records()).Id);
    }

    /// <summary>
    /// Salvage REPLACES meta.json, so it may only run where there is nothing to
    /// lose. A file that is merely unreadable this instant — held open by a
    /// scanner, behind a permission, on a cloud folder that has not hydrated —
    /// still holds the user's transcript, and overwriting it would be the data
    /// loss the whole mechanism exists to prevent.
    /// </summary>
    [Fact]
    public void An_unreadable_meta_is_left_alone_rather_than_overwritten()
    {
        var folder = Path.Combine(Layout.RecordingsRoot, "20261105-141320-DEADBEEF");
        Directory.CreateDirectory(folder);
        File.WriteAllBytes(FileLayout.AudioPcm(folder), new byte[32_000]);
        // A directory where meta.json belongs: present, and unreadable with the
        // same UnauthorizedAccessException on every OS this suite runs on.
        Directory.CreateDirectory(FileLayout.MetaJson(folder));

        var (meta, failure) = SessionMetaFile.Read(folder);

        Assert.Null(meta);
        // Unreadable, NOT missing — that distinction is what keeps salvage's
        // hands off it.
        Assert.IsType<MetaReadFailure.Unreadable>(failure);
        Assert.False(failure.MayReplaceFile);

        Store.Reindex();

        Assert.Empty(Store.Records()); // no row invented for a file that may still be good
        Assert.True(Directory.Exists(FileLayout.MetaJson(folder)), "and nothing was written over it");
    }

    /// <summary>As on the Mac: a newer file that still decodes is read as far as this build's fields go.</summary>
    [Fact]
    public void A_newer_meta_that_still_decodes_stays_visible()
    {
        var folder = Path.Combine(Layout.RecordingsRoot, "20261105-140000-22222222");
        Directory.CreateDirectory(folder);
        File.WriteAllText(FileLayout.MetaJson(folder), """
            {"schemaVersion":99,"id":"8b1c2f8e-1111-4c4c-9a9a-000000000003","startedAt":"2026-11-05T10:15:00Z",
             "status":"inserted","gapMarkers":[],"cleanedTranscript":"from the future","somethingNobodyHasHeardOf":{"a":1}}
            """);

        Store.Reindex();

        var row = Assert.Single(Store.Records());
        Assert.Equal(SessionStatus.Inserted, row.Status);
        Assert.Equal("from the future", row.CleanedTranscript);
    }

    /// <summary>Hand-authored newer-build files from shared/vectors/meta, which the Swift suite reads too.</summary>
    [Theory]
    [InlineData("newer-schema-undecodable.json")]
    [InlineData("unknown-status.json")]
    public void A_meta_from_a_newer_build_is_never_salvaged_over(string vector)
    {
        var folder = Path.Combine(Layout.RecordingsRoot, "20261105-141320-DEADBEEF");
        Directory.CreateDirectory(folder);
        File.WriteAllBytes(FileLayout.AudioPcm(folder), new byte[32_000]);
        var newer = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "vectors", "meta", vector));
        File.WriteAllText(FileLayout.MetaJson(folder), newer);

        var (_, failure) = SessionMetaFile.Read(folder);
        Store.Reindex();

        Assert.IsType<MetaReadFailure.Unrecognized>(failure);
        Assert.Empty(Store.AllIdsForTesting());
        Assert.Equal(newer, File.ReadAllText(FileLayout.MetaJson(folder)));
    }

    /// <summary>
    /// An empty folder from an interrupted key-down is not a lost dictation, so
    /// it must not become a Failed row the user has to dismiss.
    /// </summary>
    [Fact]
    public void A_folder_with_neither_meta_nor_audio_is_left_alone()
    {
        Directory.CreateDirectory(Path.Combine(Layout.RecordingsRoot, "20261105-141320-DEADBEEF"));

        Store.Reindex();

        Assert.Empty(Store.Records());
    }

    /// <summary>
    /// Absent means v1, not unreadable: a build that could not read meta.json
    /// written before the field existed would make every older dictation vanish
    /// from History at once.
    /// </summary>
    [Fact]
    public void Meta_is_written_with_a_schema_version_and_read_without_one()
    {
        var meta = new SessionMeta { Id = Guid.NewGuid(), StartedAt = Clock.GetUtcNow(), Status = SessionStatus.Inserted };
        var folder = FolderOf(meta);
        Directory.CreateDirectory(folder);
        Assert.Null(meta.SchemaVersion);

        SessionMetaFile.Write(meta, folder);

        Assert.Contains("\"schemaVersion\": 1", File.ReadAllText(FileLayout.MetaJson(folder)), StringComparison.Ordinal);
        Assert.Equal(SessionMeta.CurrentSchemaVersion, SessionMetaFile.TryRead(folder)?.SchemaVersion);
    }

    [Fact]
    public void Retryable_records_honour_codes_and_skip_manual_interruptions()
    {
        var queued = MakeSession(SessionStatus.QueuedForRetry, null, onDisk: false, code: "offline");
        var queuedNoCode = MakeSession(SessionStatus.QueuedForRetry, null, onDisk: false);
        MakeSession(SessionStatus.QueuedForRetry, null, onDisk: false, code: "recovered");
        var network = MakeSession(SessionStatus.Failed, null, onDisk: false, code: "network");
        var auth = MakeSession(SessionStatus.Failed, null, onDisk: false, code: "auth");
        MakeSession(SessionStatus.Failed, null, onDisk: false, code: "bad_request");

        Assert.Equal([Id(queued), Id(queuedNoCode), Id(network)], Store.RetryableRecords().Select(r => r.Id));
        Assert.Equal([Id(queued), Id(queuedNoCode), Id(auth)], Store.RetryableRecords(["auth"]).Select(r => r.Id));
    }

    [Fact]
    public void Persist_does_not_resurrect_a_deleted_folder()
    {
        var meta = MakeSession(SessionStatus.QueuedForRetry, null, onDisk: false);
        Store.Delete(Id(meta), removeFolder: false);
        Assert.False(Store.Persist(meta, FolderOf(meta)));
        Assert.Empty(Store.AllIdsForTesting());
    }

    [Fact]
    public void Update_transcript_rewrites_meta_and_row_and_keeps_the_raw()
    {
        var meta = MakeSession(SessionStatus.Inserted, "ask Mansur", onDisk: true);
        var record = Store.Records().Single(r => r.Id == Id(meta));

        Assert.True(Store.UpdateTranscript(record, "ask Mansour"));

        Assert.Equal("ask Mansour", Store.Records().Single(r => r.Id == Id(meta)).DisplayText);
        var saved = SessionMetaFile.TryRead(record.Folder);
        Assert.Equal("ask Mansour", saved?.CleanedTranscript);
        Assert.Equal("ask Mansur", saved?.RawTranscript);
    }

    [Fact]
    public void Update_transcript_refuses_a_row_whose_folder_is_gone()
    {
        var meta = MakeSession(SessionStatus.Inserted, "ask Mansur", onDisk: false);
        var record = Store.Records().Single(r => r.Id == Id(meta));
        Assert.False(Store.UpdateTranscript(record, "ask Mansour"));
    }

    [Fact]
    public void Visible_rows_are_words_and_things_needing_attention()
    {
        var words = MakeSession(SessionStatus.Inserted, "words", onDisk: false);
        var failed = MakeSession(SessionStatus.Failed, null, onDisk: false, code: "auth");
        var queued = MakeSession(SessionStatus.QueuedForRetry, null, onDisk: false);
        var longCancel = MakeSession(SessionStatus.Cancelled, null, onDisk: false, duration: 12);
        MakeSession(SessionStatus.Cancelled, null, onDisk: false, duration: 3);
        MakeSession(SessionStatus.Silent, null, onDisk: false);
        MakeSession(SessionStatus.Recording, null, onDisk: false);
        MakeSession(SessionStatus.Transcribing, null, onDisk: false);

        Assert.Equal([Id(longCancel), Id(queued), Id(failed), Id(words)], Store.Records().Select(r => r.Id));
    }

    [Fact]
    public void Search_escapes_like_wildcards_and_matches_app_names()
    {
        var percent = MakeSession(SessionStatus.Inserted, "grew 100% this year", onDisk: false);
        MakeSession(SessionStatus.Inserted, "grew 1000 this year", onDisk: false);
        var underscore = MakeSession(SessionStatus.Inserted, "rename snake_case", onDisk: false);

        Assert.Equal([Id(percent)], Store.Records("100%").Select(r => r.Id));
        Assert.Equal([Id(underscore)], Store.Records("e_c").Select(r => r.Id));
        Assert.Equal(2, Store.Records("GREW").Count);
    }

    [Fact]
    public void Interrupted_records_are_the_in_flight_statuses_newest_first()
    {
        var recording = MakeSession(SessionStatus.Recording, null, onDisk: false);
        var recorded = MakeSession(SessionStatus.Recorded, null, onDisk: false);
        var transcribing = MakeSession(SessionStatus.Transcribing, null, onDisk: false);
        MakeSession(SessionStatus.Inserted, "done", onDisk: false);

        Assert.Equal([Id(transcribing), Id(recorded), Id(recording)], Store.InterruptedRecords().Select(r => r.Id));
    }

    [Fact]
    public void Delete_all_sweeps_the_directory_but_spares_the_live_session()
    {
        var hidden = MakeSession(SessionStatus.Cancelled, null, onDisk: true, duration: 2);
        var live = MakeSession(SessionStatus.Recording, null, onDisk: true);

        Store.DeleteAll(removeFolders: true, sparingFolder: FolderOf(live) + Path.DirectorySeparatorChar);

        Assert.Empty(Store.AllIdsForTesting());
        Assert.False(Directory.Exists(FolderOf(hidden)));
        Assert.True(Directory.Exists(FolderOf(live)));
    }

    [Fact]
    public void Stats_count_words_and_rate_over_timed_rows()
    {
        Persist(MakeSession(SessionStatus.Inserted, null, onDisk: true, duration: 30) with { CleanedTranscript = "one two three\nfour" });
        Persist(MakeSession(SessionStatus.Inserted, null, onDisk: true) with { CleanedTranscript = "five six" });

        var stats = Store.Stats();

        Assert.Equal(6, stats.TotalWords);
        Assert.Equal(2, stats.TotalDictations);
        Assert.Equal(8, stats.AverageWordsPerMinute);
    }

    [Fact]
    public void Changed_fires_on_writes()
    {
        var changes = 0;
        Store.Changed += (_, _) => changes++;
        var meta = MakeSession(SessionStatus.Inserted, "x", onDisk: true);
        Store.Delete(Id(meta), removeFolder: true);
        Assert.Equal(2, changes);
    }

    [Fact]
    public void A_corrupt_index_is_quarantined_and_rebuilt()
    {
        using var temp = new TempLayout();
        Directory.CreateDirectory(temp.Layout.Root);
        File.WriteAllText(temp.Layout.HistoryDatabase, "this is not a database, it is a sentence");

        var store = new HistoryStore(temp.Layout);
        var meta = new SessionMeta { Id = Guid.NewGuid(), StartedAt = DateTimeOffset.UtcNow, Status = SessionStatus.Inserted, RawTranscript = "fine" };
        store.Upsert(meta, Path.Combine(temp.Layout.RecordingsRoot, "x"));

        Assert.Single(store.Records());
        Assert.Single(Directory.GetFiles(temp.Layout.Root, "history.corrupt-*.sqlite"));
    }

    [Fact]
    public void An_index_that_cannot_be_opened_is_left_where_it_is_and_History_starts_empty()
    {
        using var temp = new TempLayout();
        Directory.CreateDirectory(temp.Layout.HistoryDatabase); // SQLite cannot open a directory: not damage, just unusable

        var store = new HistoryStore(temp.Layout);

        Assert.Empty(store.Records());
        Assert.True(Directory.Exists(temp.Layout.HistoryDatabase));
        Assert.Empty(Directory.GetFiles(temp.Layout.Root, "history.corrupt-*"));
    }

    [Fact]
    public void An_index_from_a_newer_build_is_set_aside_and_rebuilt_from_the_folders()
    {
        var meta = MakeSession(SessionStatus.Inserted, "kept", onDisk: true);
        using (var connection = new Microsoft.Data.Sqlite.SqliteConnection($"Data Source={Layout.HistoryDatabase}"))
        {
            connection.Open();
            using var command = connection.CreateCommand();
            command.CommandText = "PRAGMA user_version = 99";
            command.ExecuteNonQuery();
        }
        Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools();

        var reopened = new HistoryStore(Layout);
        Assert.Empty(reopened.Records());
        reopened.Reindex();

        Assert.Equal([Id(meta)], reopened.Records().Select(r => r.Id));
        Assert.Single(Directory.GetFiles(Layout.Root, "history.newer-*.sqlite"));
    }

    [Fact]
    public void Reindex_writes_words_the_index_kept_back_into_meta_json()
    {
        var meta = MakeSession(SessionStatus.Transcribing, null, onDisk: true);
        // The final write was refused: the index has the words, the file does not.
        Store.Upsert(meta with { Status = SessionStatus.Inserted, RawTranscript = "only here" }, FolderOf(meta));

        Store.Reindex();

        var row = Assert.Single(Store.Records());
        Assert.Equal("only here", row.RawTranscript);
        Assert.Equal(SessionStatus.Inserted, row.Status);
        var onDisk = SessionMetaFile.TryRead(FolderOf(meta));
        Assert.NotNull(onDisk);
        Assert.Equal("only here", onDisk.RawTranscript);
        Assert.Equal(SessionStatus.Inserted, onDisk.Status);
    }

    [Fact]
    public void Words_written_back_survive_a_rebuilt_index()
    {
        var meta = MakeSession(SessionStatus.Transcribing, null, onDisk: true);
        Store.Upsert(meta with { Status = SessionStatus.Inserted, RawTranscript = "only here" }, FolderOf(meta));
        Store.Reindex();

        SqliteConnection.ClearAllPools();
        File.Delete(Layout.HistoryDatabase);
        var rebuilt = new HistoryStore(Layout);
        rebuilt.Reindex();

        Assert.Equal("only here", Assert.Single(rebuilt.Records()).RawTranscript);
    }

    [Fact]
    public void A_write_transaction_holds_the_write_lock_from_its_start()
    {
        // Reindex reads meta.json inside the transaction and relies on no other
        // writer landing between that read and its commit. A deferred BEGIN
        // takes no lock until the first write, so this would quietly succeed.
        using var first = new SqliteConnection($"Data Source={Layout.HistoryDatabase}");
        first.Open();
        using var held = HistoryStore.BeginWrite(first);
        using var second = new SqliteConnection($"Data Source={Layout.HistoryDatabase};Default Timeout=1");
        second.Open();

        var refused = Assert.Throws<SqliteException>(() => HistoryStore.BeginWrite(second).Dispose());
        Assert.Equal(5, refused.SqliteErrorCode & 0xFF); // SQLITE_BUSY
    }

    [Fact]
    public void Never_keep_audio_keeps_it_while_meta_json_has_no_words()
    {
        var meta = MakeSession(SessionStatus.Transcribing, null, onDisk: true);
        var audio = FileLayout.AudioPcm(FolderOf(meta));
        File.WriteAllBytes(audio, new byte[3200]);

        RetentionPolicy.PurgeAudioIfNeverKeep(
            meta with { Status = SessionStatus.Inserted, RawTranscript = "in memory only" }, FolderOf(meta),
            RetentionPolicy.NeverKeep, Microsoft.Extensions.Logging.Abstractions.NullLogger.Instance);

        Assert.True(File.Exists(audio));
    }

    [Fact]
    public void A_row_whose_folder_will_not_go_is_kept()
    {
        var meta = MakeSession(SessionStatus.Inserted, "keep me", onDisk: true);

        HistoryDeletion deleted;
        using (Unmovable.Hold(FolderOf(meta)))
        {
            deleted = Store.Delete(Id(meta), removeFolder: true);
        }

        Assert.Equal(HistoryDeletion.InUse, deleted);
        Assert.Equal([Id(meta)], Store.AllIdsForTesting());
        Assert.True(File.Exists(FileLayout.MetaJson(FolderOf(meta))));
    }

    [Fact]
    public void Delete_all_keeps_the_rows_whose_folders_stayed()
    {
        var stuck = MakeSession(SessionStatus.Inserted, "stuck", onDisk: true);

        int stayed;
        using (Unmovable.Hold(FolderOf(stuck)))
        {
            stayed = Store.DeleteAll(removeFolders: true);
        }

        Assert.Equal(1, stayed);
        Assert.Equal([Id(stuck)], Store.AllIdsForTesting());
    }

    [Fact]
    public void A_removed_folder_leaves_nothing_among_the_recordings()
    {
        var meta = MakeSession(SessionStatus.Inserted, "gone", onDisk: true);

        Assert.Equal(HistoryDeletion.Deleted, Store.Delete(Id(meta), removeFolder: true));

        Assert.False(Directory.Exists(FolderOf(meta)));
        Assert.Empty(Directory.Exists(Layout.RemovedRoot) ? Directory.GetDirectories(Layout.RemovedRoot) : []);
    }

    [Fact]
    public void Reopening_keeps_rows_and_does_not_re_run_migrations()
    {
        var meta = MakeSession(SessionStatus.Inserted, "kept", onDisk: true);
        var reopened = new HistoryStore(Layout);
        Assert.Equal([Id(meta)], reopened.Records().Select(r => r.Id));
    }

    [Fact]
    public void Every_status_is_stored_under_its_meta_json_name()
    {
        foreach (var status in Enum.GetValues<SessionStatus>())
        {
            var json = JsonSerializer.Serialize(new SessionMeta { Id = Guid.Empty, StartedAt = default, Status = status });
            Assert.Contains($"\"{status.StableId()}\"", json, StringComparison.Ordinal);
            Assert.True(SessionStatusIds.TryParse(status.StableId(), out var parsed));
            Assert.Equal(status, parsed);
        }
        Assert.False(SessionStatusIds.TryParse("fromTheFuture", out _));
    }

    private void Persist(SessionMeta meta) => Store.Persist(meta, FolderOf(meta));
}
