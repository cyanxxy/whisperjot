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

using WhisperJot.Core.History;
using WhisperJot.Core.Presentation;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class HistoryRowPresenterTests
{
    private static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(1_780_000_000);

    private static DictationRecord Row(SessionStatus status, string? transcript = null, string? code = null, TimeSpan? age = null) => new(
        Id: "id", Folder: "folder", StartedAt: Now - (age ?? TimeSpan.FromMinutes(1)), Status: status,
        TargetAppName: null, TargetProcessName: null, DurationSeconds: 3, RawTranscript: transcript,
        CleanedTranscript: transcript, ErrorCode: code, ErrorMessage: null, PipelineSeconds: null);

    [Fact]
    public void A_row_with_text_can_be_retried_while_its_audio_is_kept()
    {
        Assert.True(HistoryRowPresenter.For(Row(SessionStatus.Inserted, "words"), audioExists: true, Now).CanRetry);
    }

    [Fact]
    public void A_failed_row_carries_the_advice_its_status_line_only_summarises()
    {
        var row = Row(SessionStatus.Failed, code: "bad_request") with { ErrorMessage = "Meta Muse accepts 10 min." };
        var view = HistoryRowPresenter.For(row, audioExists: true, Now);
        Assert.Equal(("Couldn't process this one", "Meta Muse accepts 10 min."), (view.Status, view.Detail));
    }

    [Theory]
    [InlineData(SessionStatus.Recovered)]
    [InlineData(SessionStatus.QueuedForRetry)]
    public void An_earlier_failure_is_not_shown_on_a_row_that_moved_on(SessionStatus status)
    {
        var row = Row(status, "words") with { ErrorMessage = "Meta Muse accepts 10 min." };
        Assert.Equal("", HistoryRowPresenter.For(row, audioExists: true, Now).Detail);
    }

    [Fact]
    public void A_search_with_no_match_does_not_read_as_a_lost_history()
    {
        Assert.Equal("No dictations match “kubernetes”.", HistoryRowPresenter.Empty("kubernetes", "Right Ctrl"));
        Assert.Equal("Nothing here yet. Hold Right Ctrl and say hello.", HistoryRowPresenter.Empty("", "Right Ctrl"));
    }

    [Fact]
    public void A_row_with_neither_audio_nor_text_offers_no_dead_end_retry()
    {
        Assert.False(HistoryRowPresenter.For(Row(SessionStatus.Failed), audioExists: false, Now).CanRetry);
    }

    [Fact]
    public void A_crash_interruption_does_not_claim_it_retries_on_its_own()
    {
        var view = HistoryRowPresenter.For(Row(SessionStatus.QueuedForRetry, code: "recovered"), audioExists: true, Now);
        Assert.Equal("Recovered recording — Retry to transcribe it", view.Status);
    }

    [Theory]
    [InlineData(SessionStatus.Recovered)]
    [InlineData(SessionStatus.HeldSecure)]
    [InlineData(SessionStatus.CopiedToClipboard)]
    [InlineData(SessionStatus.AwaitingChip)]
    public void Rows_with_words_that_did_not_go_in_say_where_they_are(SessionStatus status)
    {
        Assert.NotEqual("", HistoryRowPresenter.For(Row(status, "words"), audioExists: true, Now).Status);
    }

    [Fact]
    public void Ready_to_paste_stops_being_claimed_once_the_clipboard_has_moved_on()
    {
        var old = Row(SessionStatus.AwaitingChip, "words", age: TimeSpan.FromHours(1));
        Assert.Equal("Wasn't pasted", HistoryRowPresenter.For(old, audioExists: true, Now).Status);
    }

    [Fact]
    public void A_cancelled_row_only_says_audio_kept_when_it_is()
    {
        Assert.Equal("Cancelled recording — audio deleted by your retention setting",
            HistoryRowPresenter.For(Row(SessionStatus.Cancelled), audioExists: false, Now).Status);
    }
}
