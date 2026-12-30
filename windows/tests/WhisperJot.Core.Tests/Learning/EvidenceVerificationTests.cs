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
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Learning;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Tests.Settings;

namespace WhisperJot.Core.Tests.Learning;

public sealed class EvidenceVerificationTests
{
    private static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(1_780_000_000);
    private static LearnedCorrection Pair(int id) => new($"wrong{id}", $"Term{id}", LearnedCorrectionKind.Spelling);

    [Fact(Explicit = true)]
    public void Expiry_and_stable_eviction_at_capacity()
    {
        string? path = Environment.GetEnvironmentVariable("JOT_EVIDENCE_CASES");
        Assert.NotNull(path);
        using var rows = JsonDocument.Parse(File.ReadAllBytes(path));
        Assert.Equal(160, rows.RootElement.GetArrayLength());
        foreach (var row in rows.RootElement.EnumerateArray())
        {
            var pending = row.GetProperty("ages").EnumerateArray()
                .Select((age, id) => new PendingCorrection(Pair(id), 1, Now.AddMilliseconds(-age.GetInt64())));
            var evidence = new LearningEvidence(pending, []);
            LearnedCorrection[] Read(string property) =>
                [.. row.GetProperty(property).EnumerateArray().Select(i => Pair(i.GetInt32()))];
            var learned = EditLearner.Accumulate(Read("request"), evidence, Now);
            Assert.Equal(Read("learned"), learned);
            Assert.True(Read("pending").SequenceEqual(evidence.Pending.Select(p => p.Correction)), row.GetProperty("name").GetString());
            Assert.All(evidence.Pending, p => Assert.True(p.Count == 1 && Now - p.LastSeen <= TimeSpan.FromDays(30)));
        }
    }

    [Fact]
    public void Batch_credits_each_evidence_key_once_and_keeps_first_spelling()
    {
        var first = Pair(0);
        var other = first with { Wrong = "WRONG0" };
        var evidence = new LearningEvidence();
        Assert.Empty(EditLearner.Accumulate([first, other], evidence, Now));
        Assert.Equal(first, Assert.Single(evidence.Pending).Correction);
        Assert.Equal([other], EditLearner.Accumulate([other, first], evidence, Now));
        Assert.Empty(evidence.Pending);
        Assert.Equal([first], EditLearner.AcceptExplicit([first, other], evidence));
    }

    [Fact]
    public void Refreshing_and_allowing_preserves_all_other_refusals()
    {
        using var temp = new TempLayout();
        var time = new FakeTimeProvider(Now);
        using var store = new LearningStore(temp.Layout, time);
        for (int id = 0; id < 200; id++)
        {
            store.Decline(Pair(id).Right);
        }
        var recency = Enumerable.Range(0, 200).ToList();
        int newcomer = 200;
        foreach (int position in new[] { 0, 1, 100, 199 })
        {
            int refreshed = recency[position];
            recency.RemoveAt(position);
            recency.Add(refreshed);
            recency.Add(newcomer);
            store.Decline(Pair(refreshed).Right.ToUpperInvariant());
            store.Decline(Pair(newcomer++).Right);
            using var check = new LearningStore(temp.Layout, time);
            Assert.Equal(recency.Select(i => $"term{i}"), check.Load().Declined);
        }
        var key = Pair(recency[0]);
        Assert.Empty(store.Record([key, Pair(999)], Now));
        store.Allow(key.Right);
        Assert.Equal(recency.Skip(1).Select(i => $"term{i}"), store.Load().Declined);
        Assert.Equal([key], store.RecordExplicit([key, Pair(recency[1])]));
        store.AllowAll();
        using var reopened = new LearningStore(temp.Layout, time);
        Assert.Empty(reopened.Load().Declined);
        Assert.Equal(Pair(999), Assert.Single(reopened.Load().Pending).Correction);
        store.Reset();
        using var cleared = new LearningStore(temp.Layout, time);
        Assert.Empty(cleared.Load().Pending);
    }

    [Fact]
    public void Month_boundary_across_reopen()
    {
        using var temp = new TempLayout();
        var offsets = new long[] { 0, 2591999999, 2592000000, 2592000001, 2678400000 };
        foreach (long millis in offsets)
        {
            for (int variant = 0; variant < 3; variant++)
            {
                var clock = new FakeTimeProvider(Now);
                var first = Pair(0);
                using (var seed = new LearningStore(temp.Layout, clock))
                {
                    seed.Reset();
                    Assert.Empty(seed.Record([first], clock.GetUtcNow()));
                }
                var next = variant switch
                {
                    1 => first with { Wrong = "WRONG0" },
                    2 => first with { Right = "TERM0" },
                    _ => first,
                };
                clock.Advance(TimeSpan.FromMilliseconds(millis));
                bool expired = millis > 2592000000;
                bool repeatKey = variant != 2;
                using (var later = new LearningStore(temp.Layout, clock))
                {
                    var heard = later.Record([next], clock.GetUtcNow());
                    Assert.Equal(repeatKey && !expired ? new[] { next } : [], heard);
                }
                using var reopened = new LearningStore(temp.Layout, clock);
                LearnedCorrection[] expected = expired ? [next] : repeatKey ? [] : [first, next];
                Assert.Equal(expected, reopened.Load().Pending.Select(p => p.Correction));
            }
        }
    }

    [Fact]
    public void One_observation_counts_once_per_spelling_key()
    {
        var learner = new EditLearner();
        var mismatches = new List<string>();
        var names = new[] { "Mansur", "mansur" };
        foreach (var original in from a in names from b in names select $"ask {a} about {b} today")
        {
            var found = learner.Corrections(original, "", "ask Mansour about Mansour today", windowIsClipped: false);
            var evidence = new LearningEvidence();
            var learned = EditLearner.Accumulate(found, evidence, Now);
            if (learned.Count != 0 || evidence.Pending.Count != 1)
            {
                mismatches.Add($"{original}: accepted={learned.Count} pending={evidence.Pending.Count}");
            }
        }
        Assert.True(mismatches.Count == 0, string.Join(" | ", mismatches));
    }

    [Fact]
    public void Undo_still_applies_after_two_hundred_other_declines()
    {
        using var temp = new TempLayout();
        var time = new FakeTimeProvider(Now);
        using var dictionary = new DictionaryStore(temp.Layout, time);
        using (var store = new LearningStore(temp.Layout, time))
        {
            var learning = new EditLearningCoordinator(dictionary, store, () => true, time: time);
            var added = Assert.IsType<LearnedWords>(learning.LearnFromFix("ask Mansur today", "ask Mansour today"));
            learning.Undo(added);
            Assert.True(store.Load().IsDeclined("MANSOUR"));
            for (int i = 1; i <= 200; i++)
            {
                var item = dictionary.AddLearned($"Other{i}");
                Assert.NotNull(item);
                Assert.True(learning.Forget(item.Id));
                if (i == 199)
                {
                    Assert.True(store.Load().IsDeclined("Mansour"));
                    Assert.Null(learning.LearnFromFix("ask Mansur today", "ask Mansour today"));
                }
            }
        }
        using var reopened = new LearningStore(temp.Layout, time);
        bool skipped = reopened.Load().IsDeclined("Mansour");
        var again = new EditLearningCoordinator(dictionary, reopened, () => true, time: time);
        var learned = again.LearnFromFix("ask Mansur today", "ask Mansour today");
        Assert.True(skipped && learned is null && dictionary.Entries.Count == 0,
            $"201st distinct removal, skipped={skipped}, learned={learned?.Headline}");
    }

    [Theory]
    [InlineData(false, null)]
    [InlineData(true, null)]
    [InlineData(false, "learning")]
    [InlineData(true, "learning")]
    [InlineData(false, "dictionary")]
    [InlineData(true, "dictionary")]
    public void Acknowledged_removal_remains_declined_after_reopening(bool undo, string? blocked)
    {
        using var temp = new TempLayout();
        var time = new FakeTimeProvider(Now);
        string staging = Path.Combine(temp.Layout.Root, $"{blocked}.json.tmp");
        using (var dictionary = new DictionaryStore(temp.Layout, time))
        using (var store = new LearningStore(temp.Layout, time))
        {
            var learning = new EditLearningCoordinator(dictionary, store, () => true, time: time);
            var added = Assert.IsType<LearnedWords>(learning.LearnFromFix("ask Mansur today", "ask Mansour today"));
            if (blocked is not null) { Directory.CreateDirectory(staging); }
            bool acknowledged = undo ? learning.Undo(added).Saved : learning.Forget(Assert.Single(added.Entries).Id);
            Assert.Equal(blocked is null, acknowledged);
            Assert.Equal(blocked == "learning", dictionary.Entries.Count != 0);
            Assert.True(store.Load().IsDeclined("Mansour"));
        }
        if (blocked is not null) { Directory.Delete(staging); }
        using var saved = new DictionaryStore(temp.Layout, time);
        using var evidence = new LearningStore(temp.Layout, time);
        if (blocked is not null)
        {
            var kept = Assert.Single(saved.Entries);
            Assert.Equal("Mansour", kept.Term);
            Assert.Equal(blocked == "dictionary", evidence.Load().IsDeclined("Mansour"));
            Assert.True(new EditLearningCoordinator(saved, evidence, () => true, time: time).Forget(kept.Id));
        }
        Assert.Empty(saved.Entries);
        using var check = new LearningStore(temp.Layout, time);
        Assert.True(check.Load().IsDeclined("Mansour"));
        var again = new EditLearningCoordinator(saved, evidence, () => true, time: time);
        var learned = again.LearnFromFix("ask Mansur today", "ask Mansour today");
        Assert.True(learned is null && evidence.Load().IsDeclined("Mansour"),
            $"blocked={blocked}, returned={learned?.Headline}");
    }

    [Fact]
    public void Normalization_alone_is_not_a_correction_and_preserves_a_real_casing_fix()
    {
        var learner = new EditLearner();
        Assert.Empty(learner.Corrections("ask Café today", "", "ask Cafe\u0301 today", false, explicitFix: true));
        Assert.True(EditLearner.LooksOrdinary("cafe\u0301"));
        var correction = Assert.Single(learner.Corrections("ask café today", "", "ask Cafe\u0301 today", false, explicitFix: true));
        Assert.Equal(LearnedCorrectionKind.Casing, correction.Kind);
        Assert.Equal("Cafe\u0301", correction.Right);
    }

    [Fact]
    public void Canonical_forms_share_evidence_but_different_right_casing_remains_distinct()
    {
        var first = new LearnedCorrection("İzmir", "Café", LearnedCorrectionKind.Spelling);
        var equivalent = first with { Wrong = "i\u0307zmir", Right = "Cafe\u0301" };
        var other = equivalent with { Right = "CAFÉ" };
        var evidence = new LearningEvidence();
        Assert.Empty(EditLearner.Accumulate([first, equivalent, other], evidence, Now));
        Assert.Equal([first, other], evidence.Pending.Select(p => p.Correction));
        Assert.Equal([equivalent], EditLearner.Accumulate([equivalent], evidence, Now));
        evidence.Decline("Cafe\u0301");
        Assert.Empty(evidence.Pending);
        Assert.True(evidence.IsDeclined("Café"));
    }

    [Fact]
    public void Older_refusals_are_normalized_and_an_unreadable_file_cannot_authorize_learning()
    {
        using var temp = new TempLayout();
        var path = Path.Combine(temp.Layout.Root, "learning.json");
        Directory.CreateDirectory(temp.Layout.Root);
        File.WriteAllText(path, """{"declined":["cafe\u0301","other","café","İzmir"]}""");
        LearningStore store;
        var correction = new LearnedCorrection("cafe", "Café", LearnedCorrectionKind.Spelling);
        using (Unreadable.Hold(path))
        {
            store = new LearningStore(temp.Layout);
            Assert.Empty(store.RecordExplicit([correction]));
            Assert.Empty(store.Record([correction], Now));
            Assert.Empty(store.Load().Pending);
        }
        using (store)
        {
            Assert.Empty(store.RecordExplicit([correction]));
            Assert.Equal(["other", "café", "i\u0307zmir"], store.Load().Declined);
            Assert.True(store.Allow("CAFE\u0301"));
        }
        using var reopened = new LearningStore(temp.Layout);
        Assert.False(reopened.Load().IsDeclined("Café"));
        Assert.True(reopened.Load().IsDeclined("I\u0307zmir"));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void Failed_reset_stays_queued_for_the_next_successful_change(bool blockRead)
    {
        using var temp = new TempLayout();
        using (var seed = new LearningStore(temp.Layout))
        {
            Assert.True(seed.Decline("Skipped"));
            Assert.Empty(seed.Record([Pair(1)], Now));
        }
        var path = Path.Combine(temp.Layout.Root, "learning.json");
        LearningStore store;
        using (blockRead ? Unreadable.Hold(path) : null)
        {
            store = new LearningStore(temp.Layout);
            if (!blockRead) { Directory.CreateDirectory(path + ".tmp"); }
            Assert.False(store.Reset());
            if (!blockRead) { Directory.Delete(path + ".tmp"); }
        }
        using (store)
        {
            Assert.True(store.Decline("Later"));
        }
        using var reopened = new LearningStore(temp.Layout);
        Assert.Empty(reopened.Load().Pending);
        Assert.Equal(["later"], reopened.Load().Declined);
    }

    [Theory]
    [InlineData("learning")]
    [InlineData("dictionary")]
    public void Undo_retries_both_files_after_a_refused_write(string blocked)
    {
        using var temp = new TempLayout();
        using var dictionary = new DictionaryStore(temp.Layout);
        using var evidence = new LearningStore(temp.Layout);
        var coordinator = new EditLearningCoordinator(dictionary, evidence, () => true);
        var notice = Assert.IsType<LearnedWords>(coordinator.LearnFromFix("ask Mansur today", "ask Mansour today"));
        string staging = Path.Combine(temp.Layout.Root, $"{blocked}.json.tmp");
        Directory.CreateDirectory(staging);
        Assert.False(coordinator.Undo(notice).Saved);
        Assert.False(coordinator.Undo(notice).Saved);
        Directory.Delete(staging);
        Assert.True(coordinator.Undo(notice).Saved);
        using var saved = new DictionaryStore(temp.Layout);
        using var skipped = new LearningStore(temp.Layout);
        Assert.Empty(saved.Entries);
        Assert.True(skipped.Load().IsDeclined("Mansour"));
    }
}
