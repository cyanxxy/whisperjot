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

public sealed class CleanupEvalTests
{
    private static readonly CleanupEval.Corpus Corpus = CleanupEval.Load();

    [Fact]
    public void The_corpus_is_well_formed()
    {
        Assert.Equal(1, Corpus.Version);
        Assert.NotEmpty(Corpus.Cases);
        Assert.NotEmpty(Corpus.MustReject);

        var ids = Corpus.Cases.Select(c => c.Id).Concat(Corpus.MustReject.Select(r => r.Id)).ToList();
        Assert.Equal(ids.Count, ids.Distinct(StringComparer.Ordinal).Count());

        foreach (var c in Corpus.Cases)
        {
            Assert.True(
                Enum.TryParse<ToneCategory>(c.Tone, ignoreCase: true, out _),
                $"{c.Id}: \"{c.Tone}\" is not a ToneCategory");
            if (c.Script is { } script)
            {
                Assert.True(CleanupEval.IsKnownScript(script), $"{c.Id}: unknown script \"{script}\"");
            }
        }
    }

    /// The matcher has to read the corpus the same way the Swift one does,
    /// otherwise the two ports disagree about what passes.
    [Fact]
    public void Every_reference_satisfies_its_own_expectations()
    {
        foreach (var c in Corpus.Cases)
        {
            var problems = CleanupEval.Failures(c.Reference, c);
            Assert.True(problems.Count == 0, $"{c.Id}: {string.Join("; ", problems)}");
        }
    }

    /// The load-bearing one: a gate that rejects a correct cleanup makes the
    /// dictation fall back to the raw transcript with nothing said about it.
    [Fact]
    public void The_gate_accepts_every_reference_cleanup()
    {
        foreach (var c in Corpus.Cases)
        {
            var verdict = ValidationGate.Validate(c.Raw, c.Reference);
            Assert.True(
                verdict.Accepted,
                $"{c.Id} [{c.Language}]: gate rejected a correct cleanup ({verdict.Reason}) — "
                    + $"raw '{c.Raw}' → clean '{c.Reference}'");
        }
    }

    [Fact]
    public void The_gate_rejects_every_known_bad_output()
    {
        foreach (var r in Corpus.MustReject)
        {
            var verdict = ValidationGate.Validate(r.Raw, r.Cleaned);
            Assert.False(verdict.Accepted, $"{r.Id}: gate accepted '{r.Cleaned}'");
            Assert.True(
                verdict.Reason?.StartsWith(r.ReasonPrefix, StringComparison.Ordinal) == true,
                $"{r.Id}: expected {r.ReasonPrefix}*, got {verdict.Reason}");
        }
    }

    /// The non-English cases only mean something while the prompt still asks
    /// for the behaviour they test, and this port's text has to carry it too.
    [Fact]
    public void The_prompt_still_asks_to_keep_the_spoken_language()
    {
        var prompt = PromptV1.CleanupPrompt("anything", ToneCategory.Neutral);
        Assert.Contains("SAME language", prompt, StringComparison.Ordinal);
        Assert.Contains("speaker's own language", prompt, StringComparison.Ordinal);
    }

    [Fact]
    public void Every_case_builds_a_prompt_carrying_its_raw_and_tone()
    {
        foreach (var c in Corpus.Cases)
        {
            Assert.True(Enum.TryParse<ToneCategory>(c.Tone, ignoreCase: true, out var tone));
            var prompt = PromptV1.CleanupPrompt(c.Raw, tone);
            Assert.Contains(c.Raw, prompt, StringComparison.Ordinal);
        }
    }
}
