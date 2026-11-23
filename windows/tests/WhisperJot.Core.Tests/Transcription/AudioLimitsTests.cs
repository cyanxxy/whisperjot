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

using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>The vendor ceilings, checked before an upload rather than discovered by it.</summary>
public sealed class AudioLimitsTests
{
    /// <summary>What F20 actually produces: a 10-minute recording at 16 kHz mono.</summary>
    private const int TypicalTenMinuteFlac = 10 * 60 * 16_000; // ~16 kB/s

    /// <summary>The same recording when it does not compress at all.</summary>
    private const int WorstCaseTenMinutePcm = 10 * 60 * 32_000;

    private static IEnumerable<TranscriptionProvider> AllProviders => Enum.GetValues<TranscriptionProvider>();

    [Fact]
    public void A_typical_capped_recording_fits_every_provider()
    {
        Assert.All(AllProviders, provider =>
            AudioLimits.CheckInlineRequest(TypicalTenMinuteFlac, provider));
    }

    /// <summary>
    /// Base64 is 4/3 of the bytes, and Gemini inlines the audio in the JSON body
    /// — so the 20 MB request ceiling is reached by ~14.5 MB of audio, which
    /// poorly-compressing 10-minute audio can exceed.
    /// </summary>
    [Fact]
    public void Gemini_counts_base64_expansion()
    {
        var error = Assert.Throws<TranscriptionException>(
            () => AudioLimits.CheckInlineRequest(WorstCaseTenMinutePcm, TranscriptionProvider.Gemini));

        Assert.Equal(TranscriptionErrorKind.BadRequest, error.Kind);
        Assert.Contains("Gemini", error.Detail, StringComparison.Ordinal);
        Assert.Contains("History", error.Detail, StringComparison.Ordinal);

        // The same bytes as a multipart upload spend no base64 overhead.
        AudioLimits.CheckUpload(WorstCaseTenMinutePcm, TranscriptionProvider.OpenAI);
    }

    /// <summary>
    /// Meta's own limit is exactly F20's recording cap, and the trailing-speech
    /// capture can tip a capped recording just past it.
    /// </summary>
    [Fact]
    public void Meta_rejects_just_over_ten_minutes()
    {
        AudioLimits.CheckDuration(TimeSpan.FromSeconds(599), TranscriptionProvider.Meta);

        var error = Assert.Throws<TranscriptionException>(
            () => AudioLimits.CheckDuration(TimeSpan.FromSeconds(601.5), TranscriptionProvider.Meta));

        Assert.Equal(TranscriptionErrorKind.BadRequest, error.Kind);
        Assert.Contains("10 min", error.Detail, StringComparison.Ordinal);

        // No other provider has a documented duration ceiling.
        Assert.All(
            AllProviders.Where(p => p != TranscriptionProvider.Meta),
            provider => AudioLimits.CheckDuration(TimeSpan.FromSeconds(601.5), provider));
    }

    /// <summary>
    /// A refusal of ours is told from the service's own 400: only the latter is
    /// worth a retry without the Dictionary.
    /// </summary>
    [Fact]
    public void Every_refusal_is_recognised_as_a_limit_and_a_vendor_400_is_not()
    {
        var duration = Assert.Throws<TranscriptionException>(
            () => AudioLimits.CheckDuration(TimeSpan.FromMinutes(11), TranscriptionProvider.Meta));
        var size = Assert.Throws<TranscriptionException>(
            () => AudioLimits.CheckInlineRequest(WorstCaseTenMinutePcm, TranscriptionProvider.Gemini));

        Assert.True(AudioLimits.IsLimit(duration));
        Assert.True(AudioLimits.IsLimit(size));
        Assert.False(AudioLimits.IsLimit(new TranscriptionException(TranscriptionErrorKind.BadRequest, "Invalid custom_vocabulary")));
        Assert.False(AudioLimits.IsLimit(new TranscriptionException(TranscriptionErrorKind.BadRequest)));
    }

    /// <summary>
    /// Byte count is an exact duration for this app, because every capture is
    /// 16 kHz mono Int16.
    /// </summary>
    [Fact]
    public void Pcm_duration_matches_the_capture_format()
    {
        Assert.Equal(1, AudioLimits.Pcm16Duration(44 + 32_000).TotalSeconds, 3);
        Assert.Equal(0, AudioLimits.Pcm16Duration(44).TotalSeconds, 3);
        Assert.Equal(0, AudioLimits.Pcm16Duration(0).TotalSeconds, 3); // a truncated file is not negative time
    }

    /// <summary>
    /// A limit that refuses an ordinary dictation would be worse than no limit at
    /// all, so the headroom is asserted rather than assumed.
    /// </summary>
    [Fact]
    public void Short_dictations_are_never_refused()
    {
        const int FiveSeconds = 5 * 16_000;

        Assert.All(AllProviders, provider =>
        {
            AudioLimits.CheckInlineRequest(FiveSeconds, provider);
            AudioLimits.CheckUpload(FiveSeconds, provider);
            AudioLimits.CheckDuration(TimeSpan.FromSeconds(5), provider);
        });
    }
}
