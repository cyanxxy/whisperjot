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

using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Session;

namespace WhisperJot.Core.Tests.History;

public sealed class HistoryReconciliationTests : RetryFixture
{
    [Fact]
    public void A_refused_correction_never_reaches_the_index()
    {
        var folder = MakeRow(SessionStatus.Inserted, transcript: "old");
        Directory.CreateDirectory(FileLayout.MetaJson(folder) + ".tmp");
        Assert.False(Store.UpdateTranscript(Record(folder), "fix"));
        Assert.Equal("old", Assert.Single(Store.Records()).DisplayText);
        Store.Reindex();
        Assert.Equal("old", Assert.Single(Store.Records()).DisplayText);
    }

    [Fact]
    public void Confirming_one_replacement_never_authorizes_overwriting_the_next()
    {
        var folder = MakeRow(SessionStatus.Inserted, transcript: "old");
        var row = Record(folder);
        Assert.True(Store.UpdateTranscript(row, "first"));
        var first = Store.SaveCorrection(row, "draft");
        Assert.False(first.Saved);
        Assert.NotNull(first.Conflict);
        Assert.Equal("first", first.Conflict.DisplayText);
        Assert.True(Store.UpdateTranscript(first.Conflict, "second"));
        var second = Store.SaveCorrection(first.Conflict, "draft");
        Assert.False(second.Saved);
        Assert.NotNull(second.Conflict);
        Assert.Equal("second", second.Conflict.DisplayText);
        Assert.Equal("second", Record(folder).DisplayText);
        Assert.True(Store.SaveCorrection(second.Conflict, "draft").Saved);
        Store.Reindex();
        Assert.Equal("draft", Assert.Single(Store.Records()).DisplayText);
    }

    [Fact]
    public void Correction_cannot_overwrite_a_different_session_in_the_same_folder()
    {
        var folder = MakeRow(SessionStatus.Inserted, transcript: "old");
        var row = Record(folder);
        var other = Meta(folder) with { Id = Guid.NewGuid() };
        SessionMetaFile.Write(other, folder);
        var before = File.ReadAllBytes(FileLayout.MetaJson(folder));
        Assert.False(Store.UpdateTranscript(row, "fix"));
        Assert.Equal(before, File.ReadAllBytes(FileLayout.MetaJson(folder)));
    }

    [Fact]
    public void A_correction_of_index_only_words_preserves_partial_audio()
    {
        var folder = MakeRow(SessionStatus.Transcribing);
        var indexed = Meta(folder) with
        {
            Status = SessionStatus.Inserted, RawTranscript = "partial", CleanedTranscript = "Partial.",
            ErrorCode = SessionMeta.PartialTranscriptCode,
        };
        Store.Upsert(indexed, folder);
        Assert.True(Store.UpdateTranscript(Assert.Single(Store.Records()), "fix"));
        Store.Reindex();
        var result = Assert.Single(Store.Records());
        Assert.Equal("partial", result.RawTranscript);
        Assert.Equal("fix", result.DisplayText);
        Assert.True(result.IsPartial);
        Assert.Equal(SessionStatus.Inserted, result.Status);
        new RetentionPolicy(Layout, Clock).PurgeExpiredAudio(-1);
        Assert.True(FileLayout.HasAudio(folder));
    }

    [Fact]
    public async Task Clock_rollback_does_not_hide_an_interruption()
    {
        MakeRow(SessionStatus.Recorded, ageSeconds: -1);
        await new RecoveryScanner(Store, Stub, () => 0, () => Chosen)
            .ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Single(Store.Records());
        Assert.Empty(Store.InterruptedRecords());
    }

    [Fact]
    public async Task A_cancel_before_stop_stays_manual_only_on_restart()
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = new(192000, TimeSpan.FromSeconds(12), []);
        h.Capture.StopDelay = TimeSpan.FromSeconds(1);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[384000], TestContext.Current.CancellationToken);
        SessionStatus? atCancel = null;
        h.Coordinator.Changed += (_, _) =>
        {
            if (h.State is WhisperJot.Core.Session.DictationState.Cancelled)
            {
                atCancel ??= Meta(folder).Status;
            }
        };
        h.Handle(HotkeyIntent.Cancel);
        Assert.Equal(SessionStatus.Cancelled, atCancel);
        Assert.IsType<WhisperJot.Core.Session.DictationState.Cancelled>(h.State);
        var copy = Directory.CreateDirectory(Path.Combine(Layout.RecordingsRoot, Path.GetFileName(folder))).FullName;
        foreach (var file in Directory.GetFiles(folder))
        {
            File.Copy(file, Path.Combine(copy, Path.GetFileName(file)));
        }
        Store.Reindex();
        Assert.Empty(Store.Records());
        SessionMetaFile.Write(Meta(copy) with { RunId = Guid.NewGuid() }, copy);
        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
        await new RecoveryScanner(Store, Stub, () => 0, () => Chosen)
            .ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(SessionStatus.Cancelled, Assert.Single(Store.Records()).Status);
        Assert.Empty(Store.RetryableRecords());
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void Insertion_keeps_a_correction_or_deletion(bool delete)
    {
        using var h = new CoordinatorHarness();
        h.Coordinator.SessionUpdated += (_, e) => Store.IndexIfPresent(e.Meta, e.Folder);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        var changed = false;
        h.Inserter.During = () =>
        {
            var record = Assert.Single(Store.Records());
            changed = delete ? Store.Delete(record.Id, true) == HistoryDeletion.Deleted : Store.UpdateTranscript(record, "fix");
        };
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.True(changed);
        Assert.Equal(delete ? null : "fix", h.Coordinator.LastResult);
        Assert.Equal(delete ? null : "fix", Store.Records().SingleOrDefault()?.DisplayText);
        Assert.Equal(delete ? null : "fix", SessionMetaFile.TryRead(folder)?.CleanedTranscript);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void A_late_persist_cannot_index_a_deleted_folder(bool all)
    {
        var folder = MakeRow(SessionStatus.QueuedForRetry);
        var record = Record(folder);
        var result = Meta(folder) with { Status = SessionStatus.Recovered, RawTranscript = "old" };
        SessionMetaFile.Write(result, folder);
        // Delete between Persist's file write and its final index step.
        if (all)
        {
            Assert.Equal(0, Store.DeleteAll(true));
        }
        else
        {
            Assert.Equal(HistoryDeletion.Deleted, Store.Delete(record.Id, true));
        }
        Assert.False(Store.IndexIfPresent(result, folder));
        Assert.False(Directory.Exists(folder));
        Assert.Empty(Store.Records());
    }
}
