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

using WhisperJot.Core.Presentation;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class PrivacySummaryTests
{
    private static PrivacySummary For(TranscriptionProvider service, bool toneMatching) =>
        PrivacySummary.For(service, toneMatching, "WhisperJot");

    /// <summary>The tone pass sends text and terms to Google whichever service transcribed.</summary>
    [Fact]
    public void An_on_device_service_with_tone_matching_does_not_claim_nothing_leaves()
    {
        var summary = For(TranscriptionProvider.Parakeet, toneMatching: true);

        Assert.Contains("Google", summary.Transcript, StringComparison.Ordinal);
        Assert.Contains("Google", summary.DictionaryTerms, StringComparison.Ordinal);
        Assert.Contains("Google", summary.Footer, StringComparison.Ordinal);
        Assert.Contains("Never leaves", summary.Audio, StringComparison.Ordinal);
    }

    [Fact]
    public void On_device_without_it_names_no_one()
    {
        var summary = For(TranscriptionProvider.Parakeet, toneMatching: false);

        Assert.DoesNotContain("Google", $"{summary.Audio}{summary.Transcript}{summary.DictionaryTerms}{summary.Footer}", StringComparison.Ordinal);
    }

    [Fact]
    public void Another_cloud_service_with_tone_matching_names_both_companies()
    {
        var summary = For(TranscriptionProvider.OpenAI, toneMatching: true);

        Assert.Contains("OpenAI", summary.Audio, StringComparison.Ordinal);
        Assert.DoesNotContain("only to the service you picked,", summary.Footer, StringComparison.Ordinal);
        Assert.Contains("Google", summary.Footer, StringComparison.Ordinal);
    }
}
