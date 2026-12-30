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

using System.Globalization;
using WhisperJot.Core.History;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class HistoryRowPresenterTests
{
    private static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(1_780_000_000);

    private static DictationRecord Row(SessionStatus status, string? transcript = null, string? code = null, TimeSpan? age = null) => new(
        Id: DictationRecord.RecordId(Guid.Empty), Folder: "folder", StartedAt: Now - (age ?? TimeSpan.FromMinutes(1)), Status: status,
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

    [Theory]
    [InlineData(SessionStatus.Inserted, "Some words may be missing")]
    [InlineData(SessionStatus.CopiedToClipboard, "Copied to the clipboard — some words may be missing")]
    public void A_transcript_the_model_did_not_finish_says_so(SessionStatus status, string line)
    {
        var row = Row(status, "words", SessionMeta.PartialTranscriptCode);
        Assert.Equal(line, HistoryRowPresenter.For(row, audioExists: true, Now).Status);
    }

    [Theory]
    [InlineData(SessionStatus.Failed, true)]
    [InlineData(SessionStatus.CopiedToClipboard, false)]
    [InlineData(SessionStatus.Recovered, false)]
    public void Only_a_failure_reads_as_a_problem(SessionStatus status, bool problem)
    {
        Assert.Equal(problem, HistoryRowPresenter.For(Row(status, "words"), audioExists: true, Now).IsProblem);
    }

    [Theory]
    [InlineData("2026-11-23T00:05:00+01:00", "Today")]
    [InlineData("2026-11-22T23:55:00+01:00", "Yesterday")]
    [InlineData("2026-11-20T12:00:00+01:00", "Friday, 20 November 2026")]
    public void A_day_turns_at_midnight_not_after_24_hours(string started, string day)
    {
        var now = DateTimeOffset.Parse("2026-11-23T00:10:00+01:00", CultureInfo.InvariantCulture);
        var at = DateTimeOffset.Parse(started, CultureInfo.InvariantCulture);
        Assert.Equal(day, HistoryRowPresenter.Day(at, now, CultureInfo.InvariantCulture));
    }

    [Fact]
    public void The_meta_line_leaves_out_what_is_not_known()
    {
        var at = DateTimeOffset.Parse("2026-11-23T14:05:00+01:00", CultureInfo.InvariantCulture);
        var row = Row(SessionStatus.Inserted, "words") with { TargetAppName = "Slack", DurationSeconds = 12.4 };
        Assert.Equal("14:05 · Slack · 12s", HistoryRowPresenter.Meta(row, at, CultureInfo.InvariantCulture));
        Assert.Equal("14:05", HistoryRowPresenter.Meta(
            row with { TargetAppName = null, DurationSeconds = null }, at, CultureInfo.InvariantCulture));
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

    [Theory]
    [InlineData(SessionStatus.QueuedForRetry, "offline", TranscriptionProvider.OpenAI, "Waiting for Parakeet — Retry to use OpenAI")]
    [InlineData(SessionStatus.QueuedForRetry, "recovered", TranscriptionProvider.OpenAI, "Recovered recording — Retry to transcribe it")]
    [InlineData(SessionStatus.Failed, "bad_request", TranscriptionProvider.OpenAI, "Couldn't process this one")]
    public void A_row_waiting_for_another_service_says_which(SessionStatus status, string code, TranscriptionProvider chosen, string line)
    {
        var meta = new SessionMeta
        {
            Id = Guid.Empty, StartedAt = Now, Status = status, ErrorCode = code, Provider = TranscriptionProvider.Parakeet.StableId(),
        };
        var selection = TranscriptionSelection.Capture(new SettingsSnapshot { TranscriptionProvider = chosen });
        var view = HistoryRowPresenter.For(Row(status, code: code), audioExists: true, Now, meta, selection);
        Assert.Equal(line, view.Status);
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

    [Theory]
    [InlineData("auth", SessionStatus.Failed)]
    [InlineData("quota", SessionStatus.Failed)]
    [InlineData("retry_after", SessionStatus.Failed)]
    [InlineData("offline", SessionStatus.QueuedForRetry)]
    [InlineData("waiting_model", SessionStatus.QueuedForRetry)]
    public void Every_automatic_claim_checks_the_bound_destination_and_recording(string code, SessionStatus status)
    {
        var selection = TranscriptionSelection.Capture(new SettingsSnapshot { TranscriptionProvider = TranscriptionProvider.OpenRouter });
        var row = Row(status, code: code);
        var meta = new SessionMeta { Id = Guid.Empty, StartedAt = Now, Status = status, ErrorCode = code }.Bind(selection);
        HistoryRowView View(SessionMeta? saved, bool? audio = true) => HistoryRowPresenter.For(row, audio, Now, saved, selection);

        Assert.Contains("retries", View(meta).Status, StringComparison.Ordinal);
        Assert.Contains("Waiting for another-model", View(meta with { RequestedModel = "another-model" }).Status, StringComparison.Ordinal);
        Assert.Contains("original endpoint", View(meta with { EndpointId = "other" }).Status, StringComparison.Ordinal);
        Assert.Contains("Original service unavailable", View(meta with { Provider = "unknown" }).Status, StringComparison.Ordinal);
        Assert.Equal("Recording details unavailable", View(null).Status);
        Assert.Equal("Recording details unavailable", View(meta with { Id = Guid.NewGuid() }).Status);
        Assert.Equal("Recording details unavailable", View(meta with { ErrorCode = "recovered" }).Status);
        Assert.StartsWith("Automatic retries stopped", View(meta with { RetryAttempts = RetryQueue.MaxAttempts }).Status, StringComparison.Ordinal);
        Assert.StartsWith("Automatic retries stopped", View(meta with { FirstRetryAt = Now - RetryQueue.RetryWindow }).Status, StringComparison.Ordinal);
        Assert.StartsWith("Retry eligible from", View(meta with { RetryNotBefore = Now.AddMinutes(2) }).Status, StringComparison.Ordinal);
        Assert.Contains("retries", View(meta with { RetryNotBefore = Now }).Status, StringComparison.Ordinal);
        Assert.Equal("Audio unavailable", View(meta, false).Status);
        Assert.Equal("Audio unavailable", View(meta, null).Status);
        Assert.False(View(meta, null).CanRetry);
        Assert.False(View(meta, false).CanRetry);
    }

    [Theory]
    [InlineData("manual_retry", "service settings")]
    [InlineData("account_action", "account access or credits")]
    public void Instructions_for_manual_action_require_audio(string code, string reason)
    {
        var row = Row(SessionStatus.Failed, code: code);
        var line = HistoryRowPresenter.For(row, true, Now).Status;
        Assert.Contains(reason, line, StringComparison.Ordinal);
        Assert.Contains("press Retry", line, StringComparison.Ordinal);
        Assert.DoesNotContain("Retry", HistoryRowPresenter.For(row, false, Now).Status, StringComparison.Ordinal);
    }
}
