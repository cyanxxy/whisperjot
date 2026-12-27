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
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.History;

public sealed class ReconciliationVerificationTests : RetryFixture
{
    private static readonly byte[] Samples = MakeSignal();

    private static byte[] MakeSignal()
    {
        var buffer = new byte[12 * FileLayout.PcmBytesPerSecond];
        for (int i = 0; i < buffer.Length; i += 2)
        {
            short sample = (short)(8000 * Math.Sin(2 * Math.PI * 437 * (i / 2) / FileLayout.SampleRate));
            System.Buffers.Binary.BinaryPrimitives.WriteInt16LittleEndian(buffer.AsSpan(i), sample);
        }
        return buffer;
    }

    private static readonly (SessionStatus Status, string? Code, string? Text)[] Shapes =
    [
        (SessionStatus.QueuedForRetry, "offline", null),
        (SessionStatus.QueuedForRetry, "recovered", null),
        (SessionStatus.Failed, "local_model", null),
        (SessionStatus.Failed, "timeout", null),
        (SessionStatus.Failed, "auth", null),
        (SessionStatus.Failed, "model", null),
        (SessionStatus.Failed, "bad_request", null),
        (SessionStatus.Inserted, null, "original"),
        (SessionStatus.Recovered, "partial", "part"),
        (SessionStatus.Cancelled, null, null),
    ];

    private string Seed(SessionStatus status, string? code, string? text, bool indexed)
    {
        var meta = new SessionMeta
        {
            Id = Guid.NewGuid(), StartedAt = Clock.GetUtcNow().AddDays(-2),
            Status = status, ErrorCode = code, RawTranscript = text, CleanedTranscript = text,
            AudioDurationSeconds = 12,
            Provider = (code == "local_model" ? TranscriptionProvider.Parakeet : TranscriptionProvider.OpenAI).StableId(),
        };
        string folder = Layout.MakeSessionFolder(meta.Id, meta.StartedAt);
        File.WriteAllBytes(FileLayout.AudioPcm(folder), Samples);
        SessionMetaFile.Write(meta, folder);
        if (indexed) { Store.Upsert(meta, folder); }
        return folder;
    }

    private static IEnumerable<((SessionStatus Status, string? Code, string? Text) Shape, int Damage, bool Indexed)> Cases() =>
        from shape in Shapes
        from damage in Enumerable.Range(0, 3)
        from indexed in new[] { false, true }
        select (shape, damage, indexed);

    private static void DamageMeta(string folder, int damage)
    {
        if (damage == 1) { File.Delete(FileLayout.MetaJson(folder)); }
        if (damage == 2) { File.WriteAllText(FileLayout.MetaJson(folder), "{"); }
    }

    [Fact(Explicit = true)]
    public async Task One_folder_cannot_spend_more_than_one_automatic_budget()
    {
        var token = TestContext.Current.CancellationToken;
        Chosen = TranscriptionProvider.OpenAI;
        Stub.AnswerAll(() => throw new TranscriptionException(TranscriptionErrorKind.Timeout));
        using var queue = MakeQueue();
        var violations = new List<string>();
        foreach (var ((status, code, _), damage, indexed) in Cases().Where(c => c.Shape.Code == "offline"))
        {
            string folder = Seed(status, code, null, indexed);
            DamageMeta(folder, damage);
            var perDrain = new List<int>();
            for (int i = 0; i < 7; i++)
            {
                Store.Reindex();
                int before = Stub.CallCount;
                await queue.DrainAsync(DrainTrigger.NetworkRestored, token);
                perDrain.Add(Stub.CallCount - before);
            }
            var final = Meta(folder);
            Assert.Equal(perDrain.Sum(), final.RetryAttempts ?? 0);
            if (damage == 0)
            {
                Assert.Equal(new[] { 1, 1, 1, 1, 1, 0, 0 }, perDrain);
                Assert.Equal("retry_exhausted", final.ErrorCode);
            }
            else if (!indexed)
            {
                Assert.All(perDrain, count => Assert.Equal(0, count));
            }
            if (perDrain.Any(count => count > 1) || perDrain.Sum() > RetryQueue.MaxAttempts)
            {
                violations.Add($"damage={damage}, indexed={indexed}, calls={string.Join(",", perDrain)}");
            }
            Clean(folder);
        }
        Assert.True(violations.Count == 0, string.Join(" | ", violations));
    }

    [Fact(Explicit = true)]
    public async Task Already_selected_retry_rechecks_the_folder_identity()
    {
        var token = TestContext.Current.CancellationToken;
        using var queue = MakeQueue();
        var violations = new List<string>();
        var scripts = from damage in Enumerable.Range(0, 3)
                      from prune in new[] { false, true }
                      select (damage, prune);
        foreach (var (damage, prune) in scripts)
        {
            string first = MakeRow(SessionStatus.QueuedForRetry, code: "offline", ageSeconds: 259_200);
            await File.WriteAllBytesAsync(FileLayout.AudioPcm(first), Samples, token);
            string second = Seed(SessionStatus.Failed, "local_model", null, true);
            string oldId = Record(second).Id;
            int before = Stub.CallCount;
            Stub.Answer(first, () =>
            {
                DamageMeta(second, damage);
                if (prune) { Assert.Equal(HistoryDeletion.Deleted, Store.Delete(oldId, removeFolder: false)); }
                Store.Reindex();
                return new TranscriptionResult("first", "First.", "test");
            });
            await queue.DrainAsync(DrainTrigger.Launch, token);
            Assert.Equal("first", Meta(first).RawTranscript);
            if (Stub.CallCount - before != 1) { violations.Add($"damage={damage}, removed={prune}"); }
            Assert.Equal(0, Store.DeleteAll(removeFolders: true));
        }
        Assert.True(violations.Count == 0, $"{violations.Count}/6 stale candidates: " + string.Join(" | ", violations));
    }

    private void Clean(string folder)
    {
        if (Directory.Exists(folder)) { Directory.Delete(folder, recursive: true); }
        Store.Reindex();
        Assert.Empty(Store.Records());
    }

    [Fact(Explicit = true)]
    public async Task Salvage_does_not_inherit_automatic_queue_membership()
    {
        var token = TestContext.Current.CancellationToken;
        var endpoint = new ScriptedTranscription();
        var router = new RoutingTranscriptionService(endpoint,
            new Dictionary<TranscriptionProvider, ITranscriptionService>
            {
                [TranscriptionProvider.OpenAI] = Stub,
                [TranscriptionProvider.Parakeet] = Stub,
            });
        var scanner = new RecoveryScanner(Store, router, () => 0, () => TranscriptionProvider.Gemini);
        using var queue = new RetryQueue(Store, router, Network, () => 0, () => TranscriptionProvider.Gemini, Clock);
        int total = 0, requests = 0, local = 0, repeated = 0;
        var first = new List<string>();
        var orders = from item in Cases()
                     from trigger in Enum.GetValues<DrainTrigger>()
                     select (item, trigger);
        foreach (var (((status, code, text), damage, indexed), trigger) in orders)
        {
            string folder = Seed(status, code, text, indexed);
            var original = Meta(folder);
            DamageMeta(folder, damage);
            int before = endpoint.CallCount;
            await scanner.ScanAndRecoverAsync(token);
            Assert.Equal(before, endpoint.CallCount);
            var recovered = Meta(folder);
            Store.Reindex();
            Assert.Equal(recovered.Id, Meta(folder).Id);
            await queue.DrainAsync(trigger, token);
            int sent = endpoint.CallCount - before;
            if (sent > 0)
            {
                Assert.Equal(TranscriptionProvider.Gemini, endpoint.SeenContext?.Provider);
                Assert.False(endpoint.SeenContext?.WasAskedForAgain);
                Assert.Equal(SessionStatus.Recovered, Meta(folder).Status);
                var bytes = await File.ReadAllBytesAsync(FileLayout.AudioPcm(folder), token);
                Assert.True(Samples.AsSpan().SequenceEqual(bytes));
                requests += sent;
                if (code == "local_model") { local += sent; }
                if (first.Count < 2) { first.Add($"{original.Provider}/{code} damage={damage} indexed={indexed} {trigger}"); }
            }
            await queue.DrainAsync(trigger, token);
            repeated += endpoint.CallCount - before - sent;
            Assert.Equal(0, Stub.CallCount);
            total++;
            Clean(folder);
        }
        Assert.Equal(240, total);
        Assert.Equal(0, repeated);
        Assert.True(requests == 0, $"{requests}/{total} unexpected automatic calls, {local} local. {string.Join(" | ", first)}");
    }

    [Fact(Explicit = true)]
    public async Task Original_destination_and_explicit_salvage_retries_still_work()
    {
        var token = TestContext.Current.CancellationToken;
        using var queue = MakeQueue();
        int sent = 0;
        var orders = from item in Cases()
                     where item.Indexed
                     from trigger in Enum.GetValues<DrainTrigger>()
                     select (item, trigger);
        foreach (var (((status, code, text), damage, indexed), trigger) in orders)
        {
            var folder = Seed(status, code, text, indexed);
            int before = Stub.CallCount;
            if (damage == 0)
            {
                Chosen = code == "local_model" ? TranscriptionProvider.Parakeet : TranscriptionProvider.OpenAI;
                bool eligible = code switch
                {
                    "offline" or "local_model" or "timeout" => true,
                    "auth" => trigger is DrainTrigger.Launch or DrainTrigger.ApiKeyChanged,
                    "model" => trigger is DrainTrigger.ApiKeyChanged or DrainTrigger.TranscriptionConfigChanged,
                    _ => false,
                };
                Store.Reindex();
                await queue.DrainAsync(trigger, token);
                Assert.Equal(eligible ? 1 : 0, Stub.CallCount - before);
                if (eligible) { Assert.Equal(Chosen, Stub.SeenContext?.Provider); }
            }
            else
            {
                Chosen = TranscriptionProvider.Gemini;
                DamageMeta(folder, damage);
                Store.Reindex();
                Assert.Equal(RetryOutcome.Recovered, await queue.RetrySingleAsync(Record(folder), token));
                await queue.DrainAsync(trigger, token);
                Assert.Equal(Chosen, Stub.SeenContext?.Provider);
                Assert.True(Stub.SeenContext?.WasAskedForAgain);
                Assert.Equal(1, Stub.CallCount - before);
            }
            sent += Stub.CallCount - before;
            Clean(folder);
        }
        Assert.Equal(96, sent);
    }

    [Fact(Explicit = true)]
    public void Rebuilding_a_folder_twice_keeps_one_row_and_one_delete_target()
    {
        int duplicates = 0, leftovers = 0, total = 0;
        foreach (var ((status, code, text), damage, indexed) in Cases())
        {
            string folder = Seed(status, code, text, indexed);
            var prior = Store.Records().SingleOrDefault();
            DamageMeta(folder, damage);
            Store.Reindex();
            if (prior is not null)
            {
                Assert.Equal(prior.Id, Record(folder).Id);
                Assert.Equal(prior.RawTranscript, Meta(folder).RawTranscript);
                Assert.Equal(prior.CleanedTranscript, Meta(folder).CleanedTranscript);
            }
            var once = Store.Records().Select(r => r.Id).Order().ToArray();
            Store.Reindex();
            var rows = Store.Records();
            Assert.NotEmpty(rows);
            Assert.Equal(once, rows.Select(r => r.Id).Order());
            Assert.All(rows, row => Assert.Equal(folder, row.Folder));
            if (rows.Count != 1) { duplicates++; }
            Assert.Equal(HistoryDeletion.Deleted, Store.Delete(Record(folder).Id, removeFolder: true));
            Assert.False(Directory.Exists(folder));
            if (Store.Records().Count != 0) { leftovers++; }
            Clean(folder);
            total++;
        }
        Assert.Equal(60, total);
        Assert.True(duplicates == 0 && leftovers == 0, $"{duplicates}/{total} duplicate rows, {leftovers} leftovers after delete");
    }

    [Fact(Explicit = true)]
    public async Task Manual_retry_sweep_and_reindex_orders()
    {
        var token = TestContext.Current.CancellationToken;
        var cases = Environment.GetEnvironmentVariable("JOT_REINDEX_CASES");
        Assert.NotNull(cases);
        var lines = cases.Split('\n', StringSplitOptions.RemoveEmptyEntries);
        Assert.Equal(324, lines.Length);
        using var queue = MakeQueue();
        var sweep = new RetentionPolicy(Layout, Clock);
        int called = 0;
        var mismatches = new List<string>();
        foreach (var line in lines)
        {
            var fields = line.Split(' ');
            string prior = fields[0], reply = fields[1], order = fields[3];
            RetentionDays = int.Parse(fields[2], CultureInfo.InvariantCulture);
            string folder = Seed(prior == "none" ? SessionStatus.Failed : SessionStatus.Inserted,
                prior == "part" ? "partial" : null, prior == "none" ? null : prior, true);
            int start = order.IndexOf('S', StringComparison.Ordinal);
            int end = order.IndexOf('R', StringComparison.Ordinal);
            void Steps(string script)
            {
                foreach (char op in script)
                {
                    if (op == 'W') { sweep.PurgeExpiredAudio(RetentionDays); }
                    else { Assert.Equal('I', op); Store.Reindex(); }
                }
            }
            Steps(order[..start]);
            var row = Record(folder);
            int before = Stub.CallCount;
            Stub.Answer(folder, () =>
            {
                Assert.True(File.Exists(FileLayout.AudioPcm(folder)));
                Steps(order[(start + 1)..end]);
                if (reply == "timeout") { throw new TranscriptionException(TranscriptionErrorKind.Timeout); }
                return new TranscriptionResult(reply, reply, "test", IsPartial: reply == "longer");
            });
            var outcome = await queue.RetrySingleAsync(row, token);
            int count = Stub.CallCount - before;
            if (count == 0) { Steps(order[(start + 1)..end]); }
            called += count;
            Steps(order[(end + 1)..]);
            Store.Reindex();
            var value = Assert.Single(Store.Records());
            var current = Meta(folder);
            Assert.Equal(row.Id, value.Id);
            Assert.Equal(current.RawTranscript, value.RawTranscript);
            Assert.Equal(current.CleanedTranscript, value.CleanedTranscript);
            Assert.Equal(current.IsPartial, value.IsPartial);
            string kind = outcome switch
            {
                RetryOutcome.Recovered => "full",
                RetryOutcome.RecoveredPartly => "partial",
                RetryOutcome.FailedKeptText => "kept",
                RetryOutcome.AudioGoneKeptText => "gone",
                RetryOutcome.Failed => "failed",
                _ => "unexpected",
            };
            bool audio = File.Exists(FileLayout.AudioPcm(folder));
            if (count != (fields[4] == "1" ? 1 : 0) || audio != (fields[5] == "1")
                || (current.RawTranscript ?? "none") != fields[6] || current.IsPartial != (fields[7] == "1") || kind != fields[8])
            {
                mismatches.Add($"{line} -> {count} {audio} {current.RawTranscript} {current.IsPartial} {kind}");
            }
            Clean(folder);
        }
        Assert.Equal(lines.Count(line => line.Split(' ')[4] == "1"), called);
        Assert.True(mismatches.Count == 0, $"{mismatches.Count}/324 mismatches: " + string.Join(" | ", mismatches.Take(3)));
    }
}
