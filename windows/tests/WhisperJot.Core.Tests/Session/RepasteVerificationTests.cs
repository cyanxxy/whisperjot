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
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Session;

public sealed class RepasteVerificationTests : RetryFixture
{
    private static string[] Lines(string variable) =>
        (Environment.GetEnvironmentVariable(variable) ?? throw new InvalidOperationException(variable))
            .Split('\n', StringSplitOptions.RemoveEmptyEntries);

    [Fact(Explicit = true)]
    public void Literal_history_search()
    {
        var patterns = Lines("JOT_SEARCH_CASES");
        Assert.Equal(84, patterns.Distinct(StringComparer.Ordinal).Count());
        var examples = new List<(string Id, string Value)>();
        foreach (var pattern in patterns)
        {
            for (int column = 0; column < 3; column++)
            {
                var meta = new SessionMeta
                {
                    Id = Guid.NewGuid(), StartedAt = Clock.GetUtcNow().AddSeconds(examples.Count), Status = SessionStatus.Inserted,
                    RawTranscript = column == 0 ? pattern : "raw", CleanedTranscript = column == 1 ? pattern : "clean",
                    TargetAppName = column == 2 ? pattern : null,
                };
                Store.Upsert(meta, Path.Combine(Layout.RecordingsRoot, meta.Id.ToString("D")));
                examples.Add((DictationRecord.RecordId(meta.Id), pattern));
            }
        }
        examples.Reverse();
        foreach (var query in patterns)
        {
            var ids = examples.Where(row => row.Value.Contains(query, StringComparison.Ordinal)).Select(row => row.Id).ToArray();
            foreach (int limit in new[] { 1, 5, 500 })
            {
                Assert.Equal(ids.Take(limit), Store.Records(query, limit).Select(row => row.Id));
            }
        }
    }

    [Theory(Explicit = true)]
    [InlineData("controls", 72)]
    [InlineData("edit", 8)]
    [InlineData("retry", 8)]
    [InlineData("delete", 8)]
    public async Task The_buffer_follows_the_last_session(string group, int count)
    {
        var cases = Lines("JOT_PASTE_CASES");
        var mismatches = new List<string>();
        int checkedCases = 0;
        foreach (var line in cases)
        {
            var fields = line.Split(' ');
            string action = fields[2];
            if ((action is "edit" or "retry" or "delete" ? action : "controls") != group)
            {
                continue;
            }
            checkedCases++;
            var result = await ReplayAsync(fields, TestContext.Current.CancellationToken);
            if (result != fields[3])
            {
                mismatches.Add($"{line} observed={result}");
            }
        }
        Assert.Equal(count, checkedCases);
        Assert.True(mismatches.Count == 0, $"{mismatches.Count} mismatches. {string.Join(" | ", mismatches.Take(3))}");
    }

    private async Task<string> ReplayAsync(string[] fields, CancellationToken cancellationToken)
    {
        using var h = new CoordinatorHarness(currentProvider: () => TranscriptionProvider.Gemini);
        string action = fields[2];
        var layout = new FileLayout(h.Sandbox);
        var db = new HistoryStore(layout);
        var c = h.Coordinator;
        c.SessionUpdated += (_, e) => db.IndexIfPresent(e.Meta, e.Folder);
        h.Transcription.Result = new TranscriptionResult("raw", "clean", "test", IsPartial: fields[1] == "1");
        h.Inserter.Outcome = fields[0] switch
        {
            "direct" => InsertionOutcome.Inserted,
            "copy" => InsertionOutcome.FellBackToClipboard,
            "changed" => InsertionOutcome.FrontmostChanged,
            "held" => InsertionOutcome.BlockedSecureField,
            _ => throw new InvalidOperationException(fields[0]),
        };
        Assert.Null(c.LastResult);
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        string folder = c.ActiveSessionFolder!;
        var original = Record(folder);
        await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[32000], cancellationToken);

        void Clear()
        {
            Assert.Equal(0, db.DeleteAll(removeFolders: true, sparingFolder: c.ActiveSessionFolder));
            c.ClearLastResult();
        }
        // The key-down snapshot predates the transcript. The editor must
        // confirm the current version before it can replace the visible text.
        bool edited = false;
        h.Inserter.During = () =>
        {
            switch (action)
            {
                case "insideEdit":
                    var stale = db.SaveCorrection(original, "fix");
                    edited = !stale.Saved && stale.Conflict is { DisplayText: "clean" } current
                        && db.UpdateTranscript(current, "fix");
                    break;
                case "insideDelete": Assert.Equal(HistoryDeletion.Deleted, db.Delete(original.Id, true)); break;
                case "insideClear": Clear(); break;
            }
        };
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        h.Inserter.During = null;
        // The coordinator catches insertion errors, including test assertions.
        Assert.Equal(action == "insideEdit", edited);
        switch (action)
        {
            case "edit": Assert.True(db.UpdateTranscript(Record(folder), "fix")); break;
            case "delete": Assert.Equal(HistoryDeletion.Deleted, db.Delete(original.Id, true)); break;
            case "clear": h.Dispatcher.Run(Clear); break;
            case "retry" or "failed":
                Stub.AnswerAll(action == "retry"
                    ? () => new TranscriptionResult("new raw", "retry", "test")
                    : Throws(new TranscriptionException(TranscriptionErrorKind.Timeout)));
                using (var retry = new RetryQueue(db, Stub, Network, () => 0, () => Chosen, Clock))
                {
                    var outcome = await retry.RetrySingleAsync(Record(folder), cancellationToken);
                    Assert.Equal(action == "retry" ? RetryOutcome.Recovered : RetryOutcome.FailedKeptText, outcome);
                }
                break;
            case "other":
                var older = new SessionMeta
                {
                    Id = Guid.NewGuid(), StartedAt = Clock.GetUtcNow().AddHours(-1), Status = SessionStatus.Inserted,
                    RawTranscript = "other", CleanedTranscript = "other",
                };
                Assert.True(db.Persist(older, layout.MakeSessionFolder(older.Id, older.StartedAt)));
                Assert.Equal(HistoryDeletion.Deleted, db.Delete(DictationRecord.RecordId(older.Id), true));
                break;
            case "cancel" or "next":
                h.Capture = new FakeCapture(h.Time);
                h.Transcription.Result = new TranscriptionResult("new raw", "new", "test");
                Assert.True(h.Handle(HotkeyIntent.Begin));
                h.Pump();
                h.Handle(action == "cancel" ? HotkeyIntent.Cancel : HotkeyIntent.Finalize);
                h.Settle();
                break;
        }
        db.Reindex();
        if (action != "next") { Assert.Equal(fields[3], db.Find(original.Id)?.DisplayText ?? "-"); }
        return c.LastResult ?? "-";
    }
}
