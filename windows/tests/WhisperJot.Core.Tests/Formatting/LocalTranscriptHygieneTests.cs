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

public sealed class LocalTranscriptHygieneTests
{
    // The same cases as TranscriptVerificationTests on macOS, with independent
    // expectations so removing or extending a credit affects the checks.
    private static readonly string[] Credits =
    [
        "Subtitles by the Amara.org community",
        "Subtitles by Amara.org",
        "Subtitles created by the Amara.org community",
        "Subtitling by the Amara.org community",
        "Amara.org",
        "Transcription by CastingWords.com",
        "Transcription by CastingWords",
        "Subs by HoneyBunny.yarn",
        "Sous-titrage Société Radio-Canada",
        "Sous-titrage ST' 501",
        "Sous-titres réalisés par la communauté d'Amara.org",
        "Sous-titres par la communauté d'Amara.org",
        "Untertitel der Amara.org-Community",
    ];

    [Fact]
    public void Credits_are_final_whole_tokens_and_only_one_is_removed()
    {
        foreach (var credit in Credits)
        {
            Assert.Empty(LocalTranscriptHygiene.Apply(credit));
            Assert.Equal(credit + " today", LocalTranscriptHygiene.Apply(credit + " today"));
            foreach (var previous in Credits)
            {
                var text = previous + " " + credit;
                Assert.Equal(WholeOnly(credit) ? text : previous, LocalTranscriptHygiene.Apply(text));
            }
        }
    }

    [Fact]
    public void Removing_a_credit_preserves_the_original_speech_including_signs()
    {
        string[] prefixes = ["-17 degrees", "-3.5", "--version", "−17 degrees", "37 degrees", "Voilà.", "東京", "فردا"];
        string[] joins = [" ", ", ", "\n", " — "];
        var cases = from credit in Credits
                    from prefix in prefixes
                    from separator in joins
                    from form in new[] { credit, credit.ToUpperInvariant() }
                    select (credit, prefix, text: prefix + separator + form);
        int count = 0;
        foreach (var (credit, prefix, text) in cases)
        {
            Assert.Equal(WholeOnly(credit) ? text : prefix, LocalTranscriptHygiene.Apply(text));
            count++;
        }
        Assert.Equal(832, count);
    }

    [Theory]
    [InlineData("  Thanks for watching.  ", "Thanks for watching.")]
    [InlineData("Call me at 5. Subtitles by the Amara.org community", "Call me at 5.")]
    [InlineData("𝒜. Sous-titrage Socie\u0301te\u0301 Radio-Canada", "𝒜.")]
    [InlineData("Subtitles by an Amara.org community", "Subtitles by an Amara.org community")]
    public void Only_known_credits_are_removed(string text, string expected) =>
        Assert.Equal(expected, LocalTranscriptHygiene.Apply(text));

    private static bool WholeOnly(string credit) => credit is "Amara.org" or "Transcription by CastingWords";
}
