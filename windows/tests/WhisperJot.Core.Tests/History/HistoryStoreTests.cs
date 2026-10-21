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
