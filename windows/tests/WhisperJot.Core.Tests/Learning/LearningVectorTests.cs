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

using WhisperJot.Core.Learning;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.Core.Tests.Learning;

/// <summary>Replays shared/vectors/learning.json, generated from the macOS EditLearner.</summary>
public sealed class LearningVectorTests
{
    private static readonly DateTimeOffset Epoch = DateTimeOffset.FromUnixTimeSeconds(1_780_000_000);

    private sealed record LearningVector(
        IReadOnlyList<string> OrdinaryWords,
        IReadOnlyList<string> Stopwords,
        IReadOnlyList<Diff> Corrections,
        IReadOnlyList<DistanceCase> EditDistance,
        IReadOnlyList<EvidenceCase> Evidence,
        IReadOnlyList<FixCase> Fixes);

    public sealed record Correction(string Wrong, string Right, string Kind)
    {
        public LearnedCorrection ToModel() => new(Wrong, Right, Kind == "casing" ? LearnedCorrectionKind.Casing : LearnedCorrectionKind.Spelling);

        public static Correction From(LearnedCorrection c) => new(c.Wrong, c.Right, c.Kind == LearnedCorrectionKind.Casing ? "casing" : "spelling");
    }

    public sealed record Diff(string Name, string Inserted, string ContextBefore, string Window, bool Clipped, bool Explicit, IReadOnlyList<Correction> Expect)
    {
        public override string ToString() => Name;
    }

    private sealed record DistanceCase(string Lhs, string Rhs, int Distance);

    public sealed record EvidenceStep(string Action, IReadOnlyList<Correction> Corrections, string? Term, double At, IReadOnlyList<Correction> ExpectLearned, int ExpectPending);

    public sealed record EvidenceCase(string Name, IReadOnlyList<EvidenceStep> Steps)
    {
        public override string ToString() => Name;
    }

    public sealed record Entry(string Term, string? Misspelling, string Source, bool? EnforceCasing);

    public sealed record FixStep(string Action, string? Original, string? Corrected, string? ExpectHeadline, IReadOnlyList<Entry> ExpectDictionary);

    public sealed record FixCase(string Name, IReadOnlyList<string> Existing, IReadOnlyList<FixStep> Steps)
    {
        public override string ToString() => Name;
    }

    private static readonly LearningVector Vector = SharedVectors.Load<LearningVector>("learning.json");
    private static readonly HashSet<string> Lexicon = [.. Vector.OrdinaryWords];
    private static readonly EditLearner Learner = new(Lexicon.Contains);

    public static TheoryData<Diff> Diffs() => [.. Vector.Corrections];

    public static TheoryData<EvidenceCase> EvidenceCases() => [.. Vector.Evidence];

    public static TheoryData<FixCase> Fixes() => [.. Vector.Fixes];

    [Theory]
    [MemberData(nameof(Diffs))]
    public void CorrectionsMatchSwift(Diff diff)
    {
        var found = Learner.Corrections(diff.Inserted, diff.ContextBefore, diff.Window, diff.Clipped, diff.Explicit);
        Assert.Equal(diff.Expect, found.Select(Correction.From).ToList());
    }

    [Fact]
    public void EditDistanceMatchesSwift()
    {
        foreach (var d in Vector.EditDistance)
        {
            Assert.True(d.Distance == EditLearner.EditDistance(d.Lhs, d.Rhs), $"{d.Lhs} → {d.Rhs}");
        }
    }

    /// <summary>A word the macOS port never learns must not be learnable here either.</summary>
    [Fact]
    public void StopwordsMatchSwift() => Assert.Equal(Vector.Stopwords, EditLearner.Stopwords.Order(StringComparer.Ordinal).ToList());

    [Theory]
    [MemberData(nameof(EvidenceCases))]
    public void EvidenceMatchesSwift(EvidenceCase evidenceCase)
    {
        var evidence = new LearningEvidence();
        foreach (var step in evidenceCase.Steps)
        {
            var corrections = step.Corrections.Select(c => c.ToModel()).ToList();
            IReadOnlyList<LearnedCorrection> learned = step.Action switch
            {
                "record" => EditLearner.Accumulate(corrections, evidence, Epoch.AddSeconds(step.At)),
                "explicit" => EditLearner.AcceptExplicit(corrections, evidence),
                _ => Decline(evidence, step.Term!),
            };
            Assert.Equal(step.ExpectLearned, learned.Select(Correction.From).ToList());
            Assert.Equal(step.ExpectPending, evidence.Pending.Count);
        }

        static IReadOnlyList<LearnedCorrection> Decline(LearningEvidence evidence, string term)
        {
            evidence.Decline(term);
            return [];
        }
    }

    [Theory]
    [MemberData(nameof(Fixes))]
    public void HistoryFixesMatchSwift(FixCase fixCase)
    {
        using var temp = new TempLayout();
        using var dictionary = new DictionaryStore(temp.Layout);
        using var evidence = new LearningStore(temp.Layout);
        foreach (var term in fixCase.Existing)
        {
            Assert.True(dictionary.Add(term));
        }
        var coordinator = new EditLearningCoordinator(dictionary, evidence, () => true, Learner);
        LearnedWords? last = null;
        foreach (var step in fixCase.Steps)
        {
            string? headline = null;
            if (step.Action == "fix")
            {
                last = coordinator.LearnFromFix(step.Original!, step.Corrected!);
                headline = last?.Headline;
            }
            else if (step.Action == "edit")
            {
                Assert.True(dictionary.Update(Assert.Single(last!.Entries).Id, step.Original!, step.Corrected));
            }
            else if (last is not null)
            {
                coordinator.Undo(last);
                last = null;
            }
            Assert.Equal(step.ExpectHeadline, headline);
            var entries = dictionary.Entries
                .Select(e => new Entry(e.Term, e.Misspelling, e.Source.ToString().ToUpperInvariant(), e.EnforceCasing))
                .ToList();
            Assert.Equal(step.ExpectDictionary.Select(e => e with { Source = e.Source.ToUpperInvariant() }).ToList(), entries);
        }
    }
}
