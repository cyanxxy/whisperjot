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
using WhisperJot.Core.Session;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class BackgroundNoticesTests
{
    [Fact]
    public void A_bad_key_says_where_to_fix_it()
    {
        Assert.Contains("API key", BackgroundNotices.Blocked(TranscriptionErrorKind.Auth).Text, StringComparison.Ordinal);
        Assert.Contains("tomorrow", BackgroundNotices.Blocked(TranscriptionErrorKind.RateLimitedDaily).Text, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(TranscriptionErrorKind.AccountAction, "account")]
    [InlineData(TranscriptionErrorKind.RetryManually, "retry from History")]
    public void Only_a_daily_limit_mentions_tomorrow(TranscriptionErrorKind kind, string instruction)
    {
        var message = BackgroundNotices.Blocked(kind).Text;
        Assert.Contains(instruction, message, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("tomorrow", message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void Distinct_missing_words_warnings_precede_the_newest_background_result()
    {
        var queue = new HeldBackgroundNotice();
        var gap = BackgroundNotices.WordsMissing(MissingWords.MicrophoneDroppedOut);
        var partial = BackgroundNotices.WordsMissing(MissingWords.ModelStoppedEarly);
        queue.Offer(BackgroundTopic.Partial, gap, pillIsFree: false);
        queue.Offer(BackgroundTopic.Recovered, BackgroundNotices.Recovered(false), pillIsFree: false);
        queue.Offer(BackgroundTopic.Partial, partial, pillIsFree: false);
        queue.Offer(BackgroundTopic.Partial, gap, pillIsFree: false);
        queue.TranscriptionSucceeded();

        Assert.Equal(gap, queue.Offer(BackgroundTopic.Drained, BackgroundNotices.Drained(1), pillIsFree: true));
        Assert.Equal(partial, queue.TakeHeld());
        Assert.Equal(BackgroundNotices.Drained(1), queue.TakeHeld());
        Assert.Null(queue.TakeHeld());
    }

    [Fact]
    public void A_notice_is_held_while_a_dictation_is_on_the_pill()
    {
        var queue = new HeldBackgroundNotice();

        Assert.Null(queue.Offer(BackgroundTopic.Drained, BackgroundNotices.Drained(2), pillIsFree: false));

        Assert.Equal(BackgroundNotices.Drained(2), queue.TakeHeld());
        Assert.Null(queue.TakeHeld());
    }

    [Fact]
    public void A_free_pill_shows_the_notice_at_once()
    {
        var queue = new HeldBackgroundNotice();
        Assert.Equal(BackgroundNotices.Recovered(isPartial: false), queue.Offer(BackgroundTopic.Recovered, BackgroundNotices.Recovered(isPartial: false), pillIsFree: true));
    }

    [Fact]
    public void A_held_blocked_notice_is_dropped_once_a_transcription_succeeds()
    {
        var queue = new HeldBackgroundNotice();
        queue.Offer(BackgroundTopic.Blocked, BackgroundNotices.Blocked(TranscriptionErrorKind.Auth), pillIsFree: false);

        queue.TranscriptionSucceeded();

        Assert.Null(queue.TakeHeld());
    }
}
