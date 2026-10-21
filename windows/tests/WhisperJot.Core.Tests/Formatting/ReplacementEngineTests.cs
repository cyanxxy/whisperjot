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

public sealed class ReplacementEngineTests
{
    private sealed record ReplacementVector(IReadOnlyList<RuleCase> Cases, IReadOnlyList<CasingCase> PropagateCase);

    public sealed record RuleCase(string Name, IReadOnlyList<ReplacementRule> Rules, string Input, string Output)
    {
        public override string ToString() => Name;
    }

    private sealed record CasingCase(string Original, string Replacement, string Wrong, string Output);

    private static readonly ReplacementVector Vector = SharedVectors.Load<ReplacementVector>("replacements.json");

    public static TheoryData<RuleCase> Cases() => [.. Vector.Cases];

    [Theory]
    [MemberData(nameof(Cases))]
    public void Rules_apply_exactly_as_on_macOS(RuleCase c)
    {
        Assert.Equal(c.Output, ReplacementEngine.Apply(c.Rules, c.Input));
    }

    [Fact]
    public void Case_propagation_matches()
    {
        Assert.All(Vector.PropagateCase, c =>
            Assert.Equal(c.Output, ReplacementEngine.PropagateCase(c.Original, c.Replacement, c.Wrong)));
    }
}
