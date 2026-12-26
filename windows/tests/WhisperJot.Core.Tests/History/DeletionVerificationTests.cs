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
using WhisperJot.Core.History;
using WhisperJot.Core.Session;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.History;

public sealed class DeletionVerificationTests : RetryFixture
{
    [Fact(Explicit = true)]
    public void Reindex_after_every_interrupted_delete_all_subset()
    {
        var active = MakeRow(SessionStatus.Recording);
        var states = new[] { SessionStatus.Inserted, SessionStatus.QueuedForRetry, SessionStatus.Cancelled, SessionStatus.Failed };
        for (int mask = 0; mask < 16; mask++)
        {
            Directory.CreateDirectory(Layout.RemovedRoot);
            var rows = states.Select(state => Record(MakeRow(state, transcript: state == SessionStatus.Inserted ? "first" : null))).ToList();
            for (int i = 0; i < rows.Count; i++)
            {
                if ((mask & (1 << i)) != 0)
                {
                    Directory.Move(rows[i].Folder, Path.Combine(Layout.RemovedRoot, $"{rows[i].Id}-{Guid.NewGuid():N}"));
                }
            }
            // Simulate process replacement before the index is cleared.
            var restarted = new HistoryStore(Layout);
            restarted.Reindex();
            Assert.Empty(Directory.GetDirectories(Layout.RemovedRoot));
            for (int i = 0; i < rows.Count; i++)
            {
                bool survivor = (mask & (1 << i)) == 0;
                Assert.Equal(survivor, restarted.Find(rows[i].Id) is not null);
                Assert.Equal(survivor, Directory.Exists(rows[i].Folder));
            }
            Assert.Equal(0, restarted.DeleteAll(removeFolders: true, sparingFolder: active));
            restarted.Reindex();
            Assert.True(File.Exists(FileLayout.AudioPcm(active)));
            Assert.All(rows, row => Assert.Null(restarted.Find(row.Id)));
        }
    }

    private static TranscriptionResult Reply(string kind) => kind switch
    {
        "full" or "partial" => new TranscriptionResult("decoded", "replacement", "test", IsPartial: kind == "partial"),
        "auth" => throw new TranscriptionException(TranscriptionErrorKind.Auth),
        "offline" => throw new TranscriptionException(TranscriptionErrorKind.Offline),
        "timeout" => throw new TranscriptionException(TranscriptionErrorKind.Timeout),
        "bad" => throw new TranscriptionException(TranscriptionErrorKind.BadRequest, "fixture"),
        _ => throw new InvalidOperationException(kind),
    };

    [Fact(Explicit = true)]
    public async Task Deletion_during_upload()
    {
        var token = TestContext.Current.CancellationToken;
        using var queue = MakeQueue();
        var scanner = new RecoveryScanner(Store, Stub, () => 0, () => Chosen);
        int notices = 0;
        queue.Drained += (_, e) => notices += e.Recovered;
        scanner.RecoveredLastDictation += (_, _) => notices++;
        var stale = new List<string>();
        var states = new[] { SessionStatus.Inserted, SessionStatus.Failed, SessionStatus.QueuedForRetry, SessionStatus.Recorded };
        var kinds = new[] { "full", "partial", "offline", "timeout", "auth", "bad" };
        var scripts = from state in states
                      from all in new[] { false, true }
                      from kind in kinds
                      select (state, all, kind);
        foreach (var (state, all, kind) in scripts)
        {
            var folder = MakeRow(state, transcript: state == SessionStatus.Inserted ? "old" : null);
            var row = Record(folder);
            int calls = Stub.CallCount;
            Stub.Answer(folder, () =>
            {
                if (all)
                {
                    Assert.Equal(0, Store.DeleteAll(removeFolders: true));
                }
                else
                {
                    Assert.Equal(HistoryDeletion.Deleted, Store.Delete(row.Id, removeFolder: true));
                }
                return Reply(kind);
            });
            switch (state)
            {
                case SessionStatus.Recorded:
                    await scanner.ScanAndRecoverAsync(token);
                    break;
                case SessionStatus.QueuedForRetry:
                    await queue.DrainAsync(cancellationToken: token);
                    break;
                default:
                    var outcome = await queue.RetrySingleAsync(row, token);
                    if (outcome != RetryOutcome.Deleted)
                    {
                        stale.Add($"{state} all={all} {kind} → {outcome}");
                    }
                    break;
            }
            Assert.Equal(calls + 1, Stub.CallCount);
            Assert.False(Directory.Exists(folder));
            Assert.Null(Store.Find(row.Id));
            Assert.False(Store.UpdateTranscript(row, "late fix"));
            Store.Reindex();
            Assert.Null(Store.Find(row.Id));
            Assert.Equal(0, notices);
        }
        Assert.True(stale.Count == 0, $"{stale.Count} stale retry outcomes. {string.Join(" | ", stale)}");
    }

    private void Apply(string edits, string folder)
    {
        foreach (char edit in edits)
        {
            var row = Record(folder);
            string value = edit == 'A' ? "fix" : "old";
            Assert.NotEqual(row.DisplayText, value);
            Assert.True(Store.UpdateTranscript(row, value));
        }
    }

    [Theory(Explicit = true)]
    [InlineData(false)]
    [InlineData(true)]
    public async Task Latest_saved_edit_wins_over_an_older_retry(bool returnsToOriginal)
    {
        var token = TestContext.Current.CancellationToken;
        string? cases = Environment.GetEnvironmentVariable("JOT_EDIT_CASES");
        Assert.NotNull(cases);
        var lines = cases.Split('\n', StringSplitOptions.RemoveEmptyEntries);
        Assert.Equal(60, lines.Length);
        using var queue = MakeQueue();
        int count = 0;
        var mismatches = new List<string>();
        foreach (string line in lines)
        {
            var fields = line.Split(' ');
            if ((fields[6] == "0") != returnsToOriginal)
            {
                continue;
            }
            count++;
            string order = fields[0], kind = fields[1];
            RetentionDays = int.Parse(fields[2], CultureInfo.InvariantCulture);
            int start = order.IndexOf('S', StringComparison.Ordinal);
            int finish = order.IndexOf('R', StringComparison.Ordinal);
            var folder = MakeRow(SessionStatus.Inserted, transcript: "old");
            Apply(order[..start], folder);
            var row = Record(folder);
            int calls = Stub.CallCount;
            Stub.Answer(folder, () =>
            {
                Apply(order[(start + 1)..finish], folder);
                return Reply(kind);
            });
            var outcome = await queue.RetrySingleAsync(row, token);
            Assert.Equal(calls + 1, Stub.CallCount);
            Apply(order[(finish + 1)..], folder);
            string? before = Store.Find(row.Id)?.DisplayText;
            Store.Reindex();
            var reopened = Store.Find(row.Id);
            Assert.NotNull(reopened);
            Assert.Equal(before, reopened.DisplayText);
            Assert.Equal(Meta(folder).CleanedTranscript, reopened.DisplayText);
            Assert.Equal(Meta(folder).RawTranscript, reopened.RawTranscript);
            bool audio = File.Exists(FileLayout.AudioPcm(folder));
            if (reopened.RawTranscript != fields[3] || reopened.DisplayText != fields[4] || audio != (fields[5] == "1"))
            {
                mismatches.Add($"{order}, {kind}, days={RetentionDays}, {outcome}, text={reopened.DisplayText}, audio={audio}");
            }
            Assert.Equal(HistoryDeletion.Deleted, Store.Delete(row.Id, removeFolder: true));
        }
        Assert.Equal(returnsToOriginal ? 2 : 58, count);
        Assert.True(mismatches.Count == 0, string.Join(" | ", mismatches));
    }
}
