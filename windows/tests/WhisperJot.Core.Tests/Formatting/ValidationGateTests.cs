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

using WhisperJot.Core.Formatting;

namespace WhisperJot.Core.Tests.Formatting;

public sealed class ValidationGateTests
{
    private sealed record GateVector(
        IReadOnlyList<VerdictCase> Verdicts,
        IReadOnlyList<TextCase> Strip,
        IReadOnlyList<TextCase> Normalize,
        IReadOnlyList<WordsCase> ContentWords,
        IReadOnlyList<TrigramCase> Trigram);

    private sealed record VerdictCase(string Raw, string Cleaned, bool Accepted, string? Reason);

    private sealed record TextCase(string Input, string Output);

    private sealed record WordsCase(string Input, IReadOnlyList<string> Words);

    private sealed record TrigramCase(string A, string B, double Similarity);

    private static readonly GateVector Vector = SharedVectors.Load<GateVector>("validation-gate.json");

    [Fact]
    public void Verdicts_match_the_macOS_gate_including_reason_codes()
    {
        Assert.NotEmpty(Vector.Verdicts);
        foreach (var c in Vector.Verdicts)
        {
            var verdict = ValidationGate.Validate(c.Raw, c.Cleaned);
            Assert.True(c.Accepted == verdict.Accepted, $"'{c.Raw}' → '{c.Cleaned}': accepted {verdict.Accepted}");
            Assert.True(c.Reason == verdict.Reason, $"'{c.Raw}' → '{c.Cleaned}': reason {verdict.Reason}, expected {c.Reason}");
        }
    }

    [Fact]
    public void Every_rejection_reason_is_covered_by_the_vector()
    {
        var reasons = Vector.Verdicts.Select(v => v.Reason?.Split('_')[0]).ToHashSet();
        Assert.Superset(new HashSet<string?> { "empty", "answer", "ai", "expansion", "shrink", "content", "negation", "quantity" }, reasons);
    }

    [Fact]
    public void Artifact_stripping_matches()
    {
        Assert.All(Vector.Strip, c => Assert.Equal(c.Output, ValidationGate.StripArtifacts(c.Input)));
    }

    [Fact]
    public void Number_normalization_matches()
    {
        Assert.All(Vector.Normalize, c => Assert.Equal(c.Output, ValidationGate.Normalize(c.Input)));
    }

    [Fact]
    public void Content_words_match()
    {
        Assert.All(Vector.ContentWords, c => Assert.Equal(c.Words, ValidationGate.ContentWords(c.Input)));
    }

    [Fact]
    public void Trigram_similarity_matches()
    {
        Assert.All(Vector.Trigram, c => Assert.Equal(c.Similarity, ValidationGate.TrigramSimilarity(c.A, c.B), 9));
    }
}
