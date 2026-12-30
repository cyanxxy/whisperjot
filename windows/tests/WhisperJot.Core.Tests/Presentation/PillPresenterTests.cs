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
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class PillPresenterTests
{
    private bool _hasKey = true;
    private readonly PillPresenter _pill;

    public PillPresenterTests() => _pill = new PillPresenter(() => "Gemini", () => _hasKey, () => "Right Ctrl");

    private PillContent Show(DictationState state, string? hint = null, SilenceReason silence = SilenceReason.NoSpeech) =>
        _pill.Present(state, hint, silence);

    [Theory]
    [InlineData(0, "0:00")]
    [InlineData(7.9, "0:07")]
    [InlineData(60, "1:00")]
    [InlineData(750, "12:30")]
    public void The_timer_counts_whole_seconds(double seconds, string text)
    {
        Assert.Equal(text, PillPresenter.Timer(TimeSpan.FromSeconds(seconds)));
    }

    [Fact]
    public void Recording_shows_the_meter_and_hands_free_says_how_to_stop()
    {
        Assert.Equal(PillKind.Listening, Show(new Warming()).Kind);
        Assert.Equal(PillKind.Listening, Show(new Recording(false)).Kind);
        Assert.Equal(new PillContent(PillKind.ListeningLocked, "Hands-free — press Right Ctrl to stop"), Show(new Recording(true)));
    }

    [Fact]
    public void Success_dismisses_quickly_and_a_clean_cancel_hides()
    {
        var success = Show(new Done(DictationOutcome.Inserted));
        Assert.Equal(PillKind.Success, success.Kind);
        Assert.Equal(TimeSpan.FromSeconds(0.7), success.DismissAfter);
        Assert.Equal(PillContent.Hidden, Show(new Cancelled()));
        Assert.Equal(PillContent.Hidden, Show(new Idle()));
    }

    [Fact]
    public void A_short_tap_coaches()
    {
        var hint = Show(new Cancelled(), DictationCoordinator.CoachTip);
        Assert.Equal(PillKind.Notice, hint.Kind);
        Assert.Equal(DictationCoordinator.CoachTip, hint.Text);
    }

    [Theory]
    [InlineData(DictationOutcome.CopiedToClipboard, "Copied — press Ctrl+V to paste")]
    [InlineData(DictationOutcome.AwaitingChip, "Delivery interrupted — copy the full text from History")]
    [InlineData(DictationOutcome.HeldForSecureField, "A password field had focus — saved to History")]
    [InlineData(DictationOutcome.QueuedForRetry, "You're offline — saved to History")]
    public void Fallbacks_say_where_the_text_went(DictationOutcome outcome, string text)
    {
        var content = Show(new Done(outcome));
        Assert.Equal(PillKind.Notice, content.Kind);
        Assert.Equal(text, content.Text);
    }

    [Fact]
    public void Two_silent_sessions_in_a_row_point_at_the_microphone()
    {
        Assert.Equal("Didn't catch any speech", Show(new Done(DictationOutcome.Silent)).Text);
        Assert.StartsWith("Didn't catch any speech — check your microphone", Show(new Done(DictationOutcome.Silent)).Text, StringComparison.Ordinal);

        Show(new Done(DictationOutcome.Inserted)); // any other ending resets the count
        Assert.Equal("Didn't catch any speech", Show(new Done(DictationOutcome.Silent)).Text);
    }

    [Fact]
    public void A_noisy_room_says_the_recording_was_kept()
    {
        Assert.Equal("Too noisy to make out speech — saved to History",
            Show(new Done(DictationOutcome.Silent), silence: SilenceReason.TooNoisy).Text);
    }

    [Fact]
    public void An_auth_failure_without_a_key_asks_for_one()
    {
        _hasKey = false;
        Assert.Equal("Add your Gemini API key in Settings — recording saved to History", Show(new Failed(DictationFailure.Auth)).Text);
        _hasKey = true;
        Assert.Equal("API key isn't working — saved to History", Show(new Failed(DictationFailure.Auth)).Text);
    }

    [Fact]
    public void A_model_on_this_pc_that_is_missing_asks_for_its_download()
    {
        var pill = new PillPresenter(() => "Parakeet", () => false, () => "Right Ctrl", serviceRunsHere: () => true);

        Assert.Equal(
            "Download Parakeet in Settings › Transcription — recording saved to History",
            pill.Present(new Failed(DictationFailure.ModelAccess), null, SilenceReason.NoSpeech).Text);
        Assert.StartsWith("Gemini refused the model", Show(new Failed(DictationFailure.ModelAccess)).Text, StringComparison.Ordinal);
    }

    [Fact]
    public void A_failure_with_a_hint_shows_the_hint()
    {
        var content = Show(new Failed(DictationFailure.Audio), DictationCoordinator.MicrophoneAccessHint);
        Assert.Equal(PillKind.Error, content.Kind);
        Assert.Equal(DictationCoordinator.MicrophoneAccessHint, content.Text);
    }

    [Theory]
    [InlineData(0, 10000000)]
    [InlineData(9999999, 1)]
    [InlineData(10000000, 10000000)]
    [InlineData(595000000, 5000000)]
    public void Clock_ticks_at_the_next_whole_second(long elapsed, long remaining)
    {
        Assert.Equal(TimeSpan.FromTicks(remaining), PillPresenter.UntilTimerChanges(TimeSpan.FromTicks(elapsed)));
    }

    [Fact]
    public void A_failed_request_does_not_promise_automatic_retry_or_assume_a_daily_limit()
    {
        Assert.Contains("retry from History", Show(new Failed(DictationFailure.BadRequest)).Text, StringComparison.Ordinal);
        Assert.Contains("account", Show(new Failed(DictationFailure.QuotaExhausted)).Text, StringComparison.Ordinal);
        Assert.DoesNotContain("shortly", Show(new Failed(DictationFailure.RateLimited)).Text, StringComparison.Ordinal);
    }

    [Fact]
    public void Every_failure_has_copy()
    {
        foreach (var failure in Enum.GetValues<DictationFailure>())
        {
            var content = Show(new Failed(failure));
            Assert.Equal(PillKind.Error, content.Kind);
            Assert.False(string.IsNullOrWhiteSpace(content.Text));
            Assert.DoesNotContain("Something went wrong", content.Text, StringComparison.Ordinal);
        }
    }
}
