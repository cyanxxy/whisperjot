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
using System.Text;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.Learning;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.Core.Tests.Learning;

public sealed class LearningVerificationTests
{
    [Fact(Explicit = true)]
    public void Every_notice_merge_keeps_order_and_latest_payload()
    {
        var input = Environment.GetEnvironmentVariable("JOT_NOTICE_CASES");
        Assert.NotNull(input);
        var cases = input.Split('\n');
        Assert.Equal(1_681, cases.Length);
        Guid[] ids = [Guid.NewGuid(), Guid.NewGuid()];
        LearnedWords Notice(string token, bool starred)
        {
            var digits = token.Where(char.IsAsciiDigit).Select(c => c - '0').ToArray();
            var entries = digits.Select(d => new DictionaryEntry(ids[d / 4], d < 4 ? "one" : "two",
                null, starred, DateTimeOffset.UnixEpoch)).ToArray();
            HashSet<Guid> Changed(int bit) => digits.Where(d => (d & bit) != 0).Select(d => ids[d / 4]).ToHashSet();
            return new LearnedWords(entries, Changed(1), Changed(2));
        }
        foreach (var line in cases)
        {
            var parts = line.Split(' ');
            Assert.Equal(3, parts.Length);
            var older = Notice(parts[0], false);
            var newer = Notice(parts[1], true);
            var expected = Notice(parts[2], false);
            var merged = older.Merging(newer);
            Assert.Equal(expected.Entries.Select(e => e.Id), merged.Entries.Select(e => e.Id));
            Assert.True(merged.CasingTurnedOn.SetEquals(expected.CasingTurnedOn), line);
            Assert.True(merged.MisspellingAdded.SetEquals(expected.MisspellingAdded), line);
            Assert.All(merged.Entries, entry => Assert.Equal(newer.Entries.Any(e => e.Id == entry.Id), entry.Starred));
        }
    }

    // FakeTimeProvider and xUnit explicit tests, checked 2026-12-26.
    [Fact(Explicit = true)]
    public void Every_evidence_transition_survives_reopening()
    {
        var input = Environment.GetEnvironmentVariable("JOT_LEARNING_CASES");
        Assert.NotNull(input);
        var cases = input.Split('\n');
        Assert.Equal(150, cases.Length);
        using var temp = new TempLayout();
        var spelling = new LearnedCorrection("Mansur", "Mansour", LearnedCorrectionKind.Spelling);
        foreach (var trace in cases)
        {
            var fields = trace.Split(' ');
            Assert.Equal(2, fields.Length);
            Assert.Equal(fields[0].Length, fields[1].Length);
            var time = new FakeTimeProvider(DateTimeOffset.FromUnixTimeSeconds(1_780_000_000));
            using (var initial = new LearningStore(temp.Layout, time))
            {
                initial.Reset();
            }
            foreach (var (action, expected) in fields[0].Zip(fields[1]))
            {
                var correction = action switch
                {
                    'x' => spelling with { Wrong = "mansur" },
                    'Y' => spelling with { Right = "MANSOUR" },
                    'C' => new LearnedCorrection("mansour", "Mansour", LearnedCorrectionKind.Casing),
                    _ => spelling,
                };
                IReadOnlyList<LearnedCorrection> result = [];
                using (var store = new LearningStore(temp.Layout, time))
                {
                    switch (action)
                    {
                        case 'X' or 'x' or 'Y' or 'C': result = store.Record([correction], time.GetUtcNow()); break;
                        case 'E': result = store.RecordExplicit([correction]); break;
                        case 'D': store.Decline("MANSOUR"); break;
                        case 'A': store.Allow("mansour"); break;
                        case 'R': store.Reset(); break;
                        case 'N' or 'O': time.Advance(TimeSpan.FromDays(action == 'N' ? 30 : 31)); break;
                        default: throw new InvalidDataException(trace);
                    }
                }
                using var reopened = new LearningStore(temp.Layout, time);
                var state = reopened.Load();
                var mask = int.Parse(expected.ToString(), NumberStyles.HexNumber, CultureInfo.InvariantCulture);
                Assert.True((mask & 8) == 0 ? result.Count == 0 : result is [var heard] && heard == correction, trace);
                Assert.True((mask & 4) == 0 ? state.Declined.Count == 0 : state.Declined is ["mansour"], trace);
                string[] words = ["Mansour", "MANSOUR"];
                var pending = words.Where((_, i) => (mask & (1 << i)) != 0).Order(StringComparer.Ordinal);
                Assert.Equal(pending, state.Pending.Select(p => p.Correction.Right).Order(StringComparer.Ordinal));
                Assert.All(state.Pending, p => Assert.True(p.Count == 1 && p.Correction.Kind == LearnedCorrectionKind.Spelling, trace));
            }
        }
    }

    [Fact]
    public void Undo_without_later_edits() => CheckUndo(laterEdits: false);

    [Fact]
    public void Undo_preserves_newer_manual_choices() => CheckUndo(laterEdits: true);

    [Theory]
    [InlineData(DictionarySource.Manual, true)]
    [InlineData(DictionarySource.Manual, false)]
    [InlineData(DictionarySource.Csv, true)]
    [InlineData(DictionarySource.Csv, false)]
    [InlineData(DictionarySource.Auto, true)]
    [InlineData(DictionarySource.Auto, false)]
    public void Merged_undo_only_reverts_the_field_still_owned_by_learning(DictionarySource source, bool spellingFirst)
    {
        using var temp = new TempLayout();
        var time = new FakeTimeProvider();
        using var dictionary = new DictionaryStore(temp.Layout, time);
        using var evidence = new LearningStore(temp.Layout, time);
        var coordinator = new EditLearningCoordinator(dictionary, evidence, () => true, time: time);
        if (source != DictionarySource.Auto)
        {
            dictionary.Save([new DictionaryEntry(Guid.NewGuid(), "Kubernetes", null, false, time.GetUtcNow(), source, false)]);
        }
        LearnedWords Learn(bool spelling) => Assert.IsType<LearnedWords>(coordinator.LearnFromFix(
            spelling ? "deploy cooper netties today" : "deploy kubernetes today", "deploy Kubernetes today"));
        var first = Learn(spellingFirst);
        var id = Assert.Single(first.Entries).Id;
        if (spellingFirst)
        {
            Assert.True(dictionary.Update(id, "Kubernetes", "KubeAlias"));
        }
        else
        {
            dictionary.ToggleCasing(id);
            dictionary.ToggleCasing(id);
        }
        dictionary.ToggleStar(id);
        var chosen = Assert.Single(dictionary.Entries);
        var merged = first.Merging(Learn(!spellingFirst));
        var undone = coordinator.Undo(merged);
        Assert.True(undone.Saved);
        Assert.Equal(id, Assert.Single(undone.Entries).Id);
        Assert.Equal(spellingFirst, undone.CasingTurnedOn.Contains(id));
        Assert.Equal(!spellingFirst, undone.MisspellingAdded.Contains(id));
        using var reopened = new DictionaryStore(temp.Layout, time);
        Assert.Equal(chosen, Assert.Single(reopened.Entries));
        Assert.True(evidence.Load().IsDeclined(chosen.Term));
    }

    // .NET NormalizationForm.FormD (2026-12-26). Compare the same canonical
    // spellings used by the Swift oracle, including both storage directions.
    [Fact]
    public void Canonical_spellings_share_one_dictionary_entry_and_one_decline()
    {
        using var temp = new TempLayout();
        var time = new FakeTimeProvider();
        using var dictionary = new DictionaryStore(temp.Layout, time);
        using var evidence = new LearningStore(temp.Layout, time);
        var violations = new List<string>();
        foreach (var word in new[] { "Café", "Åland", "Jalapeño", "آباد", "한글" })
        {
            var decomposed = word.Normalize(NormalizationForm.FormD);
            Assert.NotEqual(word, decomposed);
            foreach (var (stored, alternate) in new[] { (word, decomposed), (decomposed, word) })
            {
                evidence.Reset();
                dictionary.Save([]);
                Assert.True(dictionary.Add(stored));
                Assert.False(dictionary.Add(stored));
                var duplicate = dictionary.Add(alternate);
                evidence.Decline(stored);
                using var reopened = new LearningStore(temp.Layout, time);
                var fix = new LearnedCorrection("heard", alternate, LearnedCorrectionKind.Spelling);
                Assert.Empty(reopened.RecordExplicit([fix with { Right = stored }]));
                var learned = reopened.RecordExplicit([fix]).Count;
                reopened.Allow(alternate);
                var stillDeclined = reopened.Load().IsDeclined(stored);
                if (duplicate || dictionary.Entries.Count != 1 || learned != 0 || stillDeclined)
                {
                    violations.Add($"{word}, stored length {stored.Length}, duplicate={duplicate}, " +
                        $"accepted after decline={learned}, still declined after allow={stillDeclined}");
                }
                if (word == "Café")
                {
                    dictionary.Save([]);
                    reopened.Decline(stored);
                    var coordinator = new EditLearningCoordinator(dictionary, reopened, () => true, time: time);
                    var corrected = $"meet at {alternate} today";
                    if (coordinator.LearnFromFix("meet at Cafe today", corrected) is not null)
                    {
                        violations.Add($"History learned Café after decline, stored length {stored.Length}");
                    }
                    dictionary.Save([]);
                    reopened.Allow(stored);
                    Assert.NotNull(coordinator.LearnFromFix("meet at Cafe today", corrected));
                }
            }
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }

    private static void CheckUndo(bool laterEdits)
    {
        using var temp = new TempLayout();
        var time = new FakeTimeProvider();
        using var dictionary = new DictionaryStore(temp.Layout, time);
        using var evidence = new LearningStore(temp.Layout, time);
        var coordinator = new EditLearningCoordinator(dictionary, evidence, () => true, time: time);
        var violations = new List<string>();
        foreach (var source in new[] { DictionarySource.Manual, DictionarySource.Csv })
        {
            foreach (var order in new[] { "S", "C", "SC", "CS" })
            {
                evidence.Reset();
                var entry = new DictionaryEntry(Guid.NewGuid(), "Kubernetes", null, true, time.GetUtcNow(), source, EnforceCasing: false);
                dictionary.Save([entry]);
                LearnedWords? notice = null;
                foreach (var action in order)
                {
                    var before = action == 'S' ? "deploy cooper netties today" : "deploy kubernetes today";
                    var change = Assert.IsType<LearnedWords>(coordinator.LearnFromFix(before, "deploy Kubernetes today"));
                    notice = notice?.Merging(change) ?? change;
                }
                Assert.NotNull(notice);
                Assert.Equal(entry.Id, Assert.Single(notice.Entries).Id);
                var spelling = order.Contains('S', StringComparison.Ordinal);
                var casing = order.Contains('C', StringComparison.Ordinal);
                Assert.Equal(spelling, notice.MisspellingAdded.Contains(entry.Id));
                Assert.Equal(casing, notice.CasingTurnedOn.Contains(entry.Id));
                var replace = laterEdits && spelling;
                var choose = laterEdits && casing;
                if (replace)
                {
                    Assert.True(dictionary.Update(entry.Id, entry.Term, "KubeAlias"));
                }
                if (choose)
                {
                    dictionary.ToggleCasing(entry.Id);
                    dictionary.ToggleCasing(entry.Id);
                }
                var beforeUndo = Assert.Single(dictionary.Entries);
                if (replace)
                {
                    Assert.Equal("KubeAlias", beforeUndo.Misspelling);
                    Assert.False(beforeUndo.MisspellingIsLearned);
                }
                if (choose)
                {
                    Assert.True(beforeUndo.EnforcesCasing && beforeUndo.CasingIsChosen);
                }
                var undone = coordinator.Undo(notice);
                Assert.Equal(laterEdits ? 0 : 1, undone.Entries.Count);
                using var reopened = new DictionaryStore(temp.Layout, time);
                var saved = Assert.Single(reopened.Entries);
                Assert.Equal(entry.Id, saved.Id);
                Assert.Equal(source, saved.Source);
                Assert.True(saved.Starred);
                Assert.True(evidence.Load().IsDeclined(entry.Term));
                var after = ReplacementEngine.Apply(reopened.ReplacementRules(), "KubeAlias kubernetes");
                var wanted = (replace ? "Kubernetes" : "KubeAlias") + (choose ? " Kubernetes" : " kubernetes");
                if (saved.Misspelling != (replace ? "KubeAlias" : null) || saved.EnforcesCasing != choose || after != wanted)
                {
                    violations.Add($"{source}, learned {order}, later edits={laterEdits}, expected {wanted}, got {after}");
                }
            }
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }
}
