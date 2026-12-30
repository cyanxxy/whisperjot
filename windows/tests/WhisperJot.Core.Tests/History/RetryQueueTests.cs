// Copyright 2026 Google LLC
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
using WhisperJot.Core.Network;
using WhisperJot.Core.Session;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.History;

public sealed class RetryQueueTests : RetryFixture
{
    private static TranscriptionException Error(TranscriptionErrorKind kind, string? detail = null, string? model = null) =>
        new(kind, detail, model);

    [Theory]
    [InlineData(TranscriptionErrorKind.Offline, RetryOutcome.Offline)]
    [InlineData(TranscriptionErrorKind.RateLimitedTransient, RetryOutcome.FailedKeptText)]
    public async Task Failed_manual_retry_preserves_words_saved_only_in_the_index(
        TranscriptionErrorKind error, RetryOutcome expected)
    {
        var folder = MakeRow(SessionStatus.QueuedForRetry, "offline");
        var blocked = Directory.CreateDirectory(FileLayout.MetaJson(folder) + ".tmp");
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;
        await queue.DrainAsync(cancellationToken: token);
        var visible = Assert.Single(Store.Records());
        Assert.Equal("Hello.", visible.DisplayText);
        Assert.Null(Meta(folder).RawTranscript);
        blocked.Delete();

        Stub.Answer(folder, Throws(Error(error)));
        Assert.Equal(expected, await queue.RetrySingleAsync(visible, token));
        Assert.Equal("Hello.", Assert.Single(Store.Records()).DisplayText);
        Store.Reindex();
        Assert.Equal("Hello.", Meta(folder).CleanedTranscript);
        Assert.Equal(SessionStatus.Recovered, Meta(folder).Status);
    }

    [Theory]
    [InlineData(true, RetryOutcome.FailedKeptText, "Hello.")]
    [InlineData(false, RetryOutcome.Recovered, "Replacement.")]
    public async Task Only_a_complete_retry_can_replace_a_complete_index_only_transcript(
        bool partial, RetryOutcome expected, string displayed)
    {
        var folder = MakeRow(SessionStatus.QueuedForRetry, "offline");
        var blocked = Directory.CreateDirectory(FileLayout.MetaJson(folder) + ".tmp");
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;
        await queue.DrainAsync(cancellationToken: token);
        Assert.Null(Meta(folder).RawTranscript);
        blocked.Delete();

        Stub.Answer(folder, () => new TranscriptionResult("replacement", "Replacement.", "test", partial));
        Assert.Equal(expected, await queue.RetrySingleAsync(Assert.Single(Store.Records()), token));
        Store.Reindex();
        Assert.Equal(displayed, Meta(folder).CleanedTranscript);
        Assert.Equal(displayed, Assert.Single(Store.Records()).DisplayText);
    }

    [Fact]
    public async Task Switching_service_stops_the_current_drain()
    {
        var first = MakeRow(SessionStatus.QueuedForRetry, "offline", ageSeconds: 900);
        var second = MakeRow(SessionStatus.QueuedForRetry, "offline", ageSeconds: 60);
        Chosen = TranscriptionProvider.Gemini;
        Stub.Answer(first, () =>
        {
            Chosen = TranscriptionProvider.OpenAI;
            throw Error(TranscriptionErrorKind.Timeout);
        });
        using var queue = MakeQueue();
        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal(1, Stub.CallCount);
        Assert.Equal(SessionStatus.QueuedForRetry, Meta(second).Status);
    }

    [Fact]
    public async Task Switching_service_resets_transient_failures_for_legacy_rows()
    {
        var token = TestContext.Current.CancellationToken;
        Chosen = TranscriptionProvider.Gemini;
        using var queue = MakeQueue();
        var row = MakeRow(SessionStatus.QueuedForRetry, "offline");
        Stub.Answer(row, () =>
        {
            Chosen = TranscriptionProvider.OpenAI;
            Stub.Answer(row, () => new TranscriptionResult("x", "x", "x"));
            Assert.True(queue.DrainAsync(DrainTrigger.ApiKeyChanged, token).IsCompletedSuccessfully);
            throw Error(TranscriptionErrorKind.Network, "http_500");
        });
        await queue.StartAsync(token);
        Assert.Equal(2, Stub.CallCount);
        Assert.Equal(TranscriptionProvider.OpenAI, Stub.SeenContext?.Provider);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task Correcting_a_valid_Azure_name_reopens_auth_failures()
    {
        Chosen = TranscriptionProvider.Microsoft;
        var row = MakeRow(SessionStatus.Failed, "auth", madeFor: Chosen);
        var before = new SettingsSnapshot { TranscriptionProvider = Chosen, MicrosoftResource = "wrong" };
        var trigger = DrainTriggerRules.ForConfigChange(before, before with { MicrosoftResource = "correct" });
        Assert.NotNull(trigger);
        using var queue = MakeQueue();
        await queue.DrainAsync(trigger.Value, TestContext.Current.CancellationToken);
        Assert.Equal(1, Stub.CallCount);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    // MARK: Head-of-line blocking

    [Fact]
    public async Task A_transient_failure_does_not_block_newer_rows()
    {
        var stuck = MakeRow(SessionStatus.QueuedForRetry, "offline", ageSeconds: 900);
        var fine = MakeRow(SessionStatus.QueuedForRetry, "offline", ageSeconds: 60);
        Stub.Answer(stuck, Throws(Error(TranscriptionErrorKind.Network, "http_503")));
        using var queue = MakeQueue();
        var drained = 0;
        queue.Drained += (_, e) => drained = e.Recovered;

        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(SessionStatus.Recovered, Meta(fine).Status);
        Assert.Equal(1, drained);
        Assert.Equal(SessionStatus.QueuedForRetry, Meta(stuck).Status);
        Assert.Equal(1, Meta(stuck).RetryAttempts);
    }

    [Fact]
    public async Task Offline_pauses_the_whole_drain_without_spending_attempts()
    {
        var first = MakeRow(SessionStatus.QueuedForRetry, "offline", ageSeconds: 900);
        MakeRow(SessionStatus.QueuedForRetry, "offline", ageSeconds: 60);
        Stub.Answer(first, Throws(Error(TranscriptionErrorKind.Offline)));
        using var queue = MakeQueue();

        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(1, Stub.CallCount);
        Assert.Null(Meta(first).RetryAttempts);
    }

    [Fact]
    public async Task A_transport_error_while_the_path_is_down_counts_as_offline()
    {
        Network.Set(NetworkStatus.Offline);
        var first = MakeRow(SessionStatus.Failed, "network", ageSeconds: 900);
        MakeRow(SessionStatus.QueuedForRetry, ageSeconds: 60);
        Stub.AnswerAll(Throws(Error(TranscriptionErrorKind.Network, "-1004")));
        using var queue = MakeQueue();

        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(1, Stub.CallCount);
        Assert.Null(Meta(first).RetryAttempts);
    }

    [Fact]
    public async Task Gives_up_after_max_attempts_and_stays_manually_retryable()
    {
        var stuck = MakeRow(SessionStatus.QueuedForRetry, "offline");
        Stub.Answer(stuck, Throws(Error(TranscriptionErrorKind.Timeout)));
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;

        for (var i = 1; i < RetryQueue.MaxAttempts; i++)
        {
            await queue.DrainAsync(cancellationToken: token);
        }
        Assert.Equal(SessionStatus.QueuedForRetry, Meta(stuck).Status);
        await queue.DrainAsync(cancellationToken: token);

        Assert.Equal(SessionStatus.Failed, Meta(stuck).Status);
        Assert.Equal("retry_exhausted", Meta(stuck).ErrorCode);
        await queue.DrainAsync(cancellationToken: token);
        Assert.Equal(RetryQueue.MaxAttempts, Stub.CallCount);

        Stub.Answer(stuck, () => new TranscriptionResult("late", "Late.", "stub"));
        Assert.Equal(RetryOutcome.Recovered, await queue.RetrySingleAsync(Record(stuck), token));
        Assert.Equal("Late.", Meta(stuck).CleanedTranscript);
    }

    [Fact]
    public async Task Gives_up_after_twenty_four_hours_of_trying()
    {
        var stuck = MakeRow(SessionStatus.Failed, "timeout");
        Stub.Answer(stuck, Throws(Error(TranscriptionErrorKind.Timeout)));
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;

        await queue.DrainAsync(cancellationToken: token);
        Assert.Equal("timeout", Meta(stuck).ErrorCode);
        Clock.Advance(RetryQueue.RetryWindow + TimeSpan.FromMinutes(1));
        await queue.DrainAsync(cancellationToken: token);

        Assert.Equal("retry_exhausted", Meta(stuck).ErrorCode);
    }

    [Fact]
    public async Task An_old_row_gets_its_full_budget_after_a_long_offline_stretch()
    {
        var old = MakeRow(SessionStatus.QueuedForRetry, "offline", ageSeconds: 3 * 86_400);
        Stub.Answer(old, Throws(Error(TranscriptionErrorKind.Network, "http_500")));
        using var queue = MakeQueue();

        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(SessionStatus.QueuedForRetry, Meta(old).Status);
        Assert.Equal(1, Meta(old).RetryAttempts);
    }

    [Fact]
    public async Task A_bad_request_fails_that_row_and_the_drain_moves_on()
    {
        var bad = MakeRow(SessionStatus.QueuedForRetry, ageSeconds: 900);
        var fine = MakeRow(SessionStatus.QueuedForRetry, ageSeconds: 60);
        Stub.Answer(bad, Throws(Error(TranscriptionErrorKind.BadRequest, "Invalid value")));
        using var queue = MakeQueue();

        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(SessionStatus.Failed, Meta(bad).Status);
        Assert.Equal("bad_request", Meta(bad).ErrorCode);
        Assert.Equal(SessionStatus.Recovered, Meta(fine).Status);
    }

    [Fact]
    public async Task Corrupt_audio_is_unreadable_not_waiting_for_network()
    {
        var broken = MakeRow(SessionStatus.QueuedForRetry);
        Stub.Answer(broken, Throws(new InvalidDataException("empty")));
        using var queue = MakeQueue();

        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(SessionStatus.Failed, Meta(broken).Status);
        Assert.Equal("audio_unreadable", Meta(broken).ErrorCode);
    }

    // MARK: Whose recording it is

    /// <summary>Switching services must not hand the new one audio that was meant for another, or for this PC alone.</summary>
    [Fact]
    public async Task A_recording_waits_for_the_service_it_was_made_for()
    {
        var local = MakeRow(SessionStatus.QueuedForRetry, "offline", madeFor: TranscriptionProvider.Parakeet);
        var before = MakeRow(SessionStatus.QueuedForRetry, "offline");
        Chosen = TranscriptionProvider.OpenAI;
        using var queue = MakeQueue();

        await queue.DrainAsync(DrainTrigger.ApiKeyChanged, TestContext.Current.CancellationToken);

        Assert.Equal((SessionStatus.QueuedForRetry, "offline", null), (Meta(local).Status, Meta(local).ErrorCode, Meta(local).RetryAttempts));
        Assert.Equal(SessionStatus.Recovered, Meta(before).Status); // from before services were recorded

        Chosen = TranscriptionProvider.Parakeet;
        await queue.DrainAsync(DrainTrigger.ApiKeyChanged, TestContext.Current.CancellationToken);
        Assert.Equal(SessionStatus.Recovered, Meta(local).Status);
        Assert.False(Stub.SeenContext?.WasAskedForAgain);
    }

    [Fact]
    public async Task Retry_sends_it_to_the_service_chosen_now()
    {
        var row = MakeRow(SessionStatus.QueuedForRetry, "offline", madeFor: TranscriptionProvider.Parakeet);
        Chosen = TranscriptionProvider.OpenAI;
        using var queue = MakeQueue();

        Assert.Equal(RetryOutcome.Recovered, await queue.RetrySingleAsync(Record(row), TestContext.Current.CancellationToken));

        Assert.Equal(TranscriptionProvider.OpenAI.StableId(), Meta(row).Provider);
        Assert.True(Stub.SeenContext?.WasAskedForAgain);
    }

    // MARK: Walls

    [Fact]
    public async Task An_auth_wall_stops_after_one_attempt_and_keeps_every_promise()
    {
        var rows = Enumerable.Range(0, 3).Select(i => MakeRow(SessionStatus.QueuedForRetry, ageSeconds: 900 - i)).ToList();
        Stub.AnswerAll(Throws(Error(TranscriptionErrorKind.Auth)));
        using var queue = MakeQueue();
        var blocked = new List<TranscriptionErrorKind>();
        queue.DrainBlocked += (_, e) => blocked.Add(e.Error.Kind);

        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(1, Stub.CallCount);
        Assert.Equal([TranscriptionErrorKind.Auth], blocked);
        Assert.All(rows, row => Assert.Equal(SessionStatus.QueuedForRetry, Meta(row).Status));
    }

    [Fact]
    public async Task Auth_rows_come_back_when_the_key_changes()
    {
        var row = MakeRow(SessionStatus.Failed, "auth");
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;

        await queue.DrainAsync(DrainTrigger.NetworkRestored, token);
        Assert.Equal(0, Stub.CallCount);

        await queue.DrainAsync(DrainTrigger.ApiKeyChanged, token);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    /// <summary>
    /// The user switched to a service that knows fewer languages, which drains
    /// the queue. Its silence must not cost the row the retry it was promised.
    /// </summary>
    [Fact]
    public async Task An_empty_answer_spends_an_attempt_and_the_row_keeps_waiting()
    {
        var row = MakeRow(SessionStatus.Failed, "auth");
        Stub.Answer(row, Throws(Error(TranscriptionErrorKind.EmptyTranscript)));
        using var queue = MakeQueue();

        await queue.DrainAsync(DrainTrigger.ApiKeyChanged, TestContext.Current.CancellationToken);

        Assert.Equal(SessionStatus.Failed, Meta(row).Status);
        Assert.Equal("auth", Meta(row).ErrorCode);
        Assert.Equal(1, Meta(row).RetryAttempts);
    }

    [Fact]
    public async Task Auth_rows_are_retried_on_launch()
    {
        var row = MakeRow(SessionStatus.Failed, "auth");
        using var queue = MakeQueue();
        await queue.DrainAsync(DrainTrigger.Launch, TestContext.Current.CancellationToken);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task Quota_rows_wait_for_the_next_quota_day()
    {
        var row = MakeRow(SessionStatus.Failed, "quota", ageSeconds: 60);
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;

        await queue.DrainAsync(DrainTrigger.NetworkRestored, token);
        Assert.Equal(0, Stub.CallCount);

        Clock.Advance(TimeSpan.FromSeconds(86_400 + 60));
        await queue.DrainAsync(DrainTrigger.NetworkRestored, token);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task Quota_rows_are_retried_on_key_change()
    {
        var row = MakeRow(SessionStatus.Failed, "quota", ageSeconds: 60);
        using var queue = MakeQueue();
        await queue.DrainAsync(DrainTrigger.ApiKeyChanged, TestContext.Current.CancellationToken);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task Model_rows_come_back_when_the_model_changes()
    {
        var row = MakeRow(SessionStatus.Failed, "model");
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;

        await queue.DrainAsync(DrainTrigger.Launch, token);
        Assert.Equal(0, Stub.CallCount);

        await queue.DrainAsync(DrainTrigger.TranscriptionConfigChanged, token);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task A_model_wall_fails_the_row_and_stops_the_drain()
    {
        var first = MakeRow(SessionStatus.QueuedForRetry, ageSeconds: 900);
        var second = MakeRow(SessionStatus.QueuedForRetry, ageSeconds: 60);
        Stub.AnswerAll(Throws(Error(TranscriptionErrorKind.ModelUnavailable, "not found", "gemini")));
        using var queue = MakeQueue();

        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(1, Stub.CallCount);
        Assert.Equal("model", Meta(first).ErrorCode);
        Assert.Equal(SessionStatus.QueuedForRetry, Meta(second).Status);
    }

    [Fact]
    public async Task Recovered_interruptions_are_not_auto_drained()
    {
        var row = MakeRow(SessionStatus.QueuedForRetry, "recovered");
        using var queue = MakeQueue();
        await queue.DrainAsync(DrainTrigger.Launch, TestContext.Current.CancellationToken);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(SessionStatus.QueuedForRetry, Meta(row).Status);
    }

    [Fact]
    public async Task The_drain_never_reuploads_and_recovers_stored_words()
    {
        var withText = MakeRow(SessionStatus.QueuedForRetry, transcript: "already here", audio: false);
        using var queue = MakeQueue();
        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(SessionStatus.Recovered, Meta(withText).Status);
        Assert.Equal("already here", Meta(withText).RawTranscript);
    }

    [Fact]
    public async Task Missing_audio_without_text_fails_as_purged()
    {
        var row = MakeRow(SessionStatus.QueuedForRetry, audio: false);
        using var queue = MakeQueue();
        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal("audio_purged", Meta(row).ErrorCode);
    }

    // MARK: Manual Retry

    [Fact]
    public async Task Manual_retry_re_transcribes_a_row_that_has_text()
    {
        var row = MakeRow(SessionStatus.Inserted, transcript: "old words");
        Stub.Answer(row, () => new TranscriptionResult("new words", "New words.", "stub"));
        using var queue = MakeQueue();

        Assert.Equal(RetryOutcome.Recovered, await queue.RetrySingleAsync(Record(row), TestContext.Current.CancellationToken));

        Assert.Equal(1, Stub.CallCount);
        Assert.Equal("New words.", Meta(row).CleanedTranscript);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    /// <summary>
    /// Fix saved while the retry was uploading. The retry's answer was asked for
    /// before the fix, so it must not land on top of it.
    /// </summary>
    [Fact]
    public async Task Manual_retry_keeps_a_fix_saved_while_it_ran()
    {
        var row = MakeRow(SessionStatus.Inserted, transcript: "old words");
        Stub.Answer(row, () =>
        {
            // What HistoryStore.UpdateTranscript writes first: meta.json.
            SessionMetaFile.Write(Meta(row) with { CleanedTranscript = "My fix." }, row);
            return new TranscriptionResult("new words", "New words.", "stub");
        });
        using var queue = MakeQueue();

        Assert.Equal(RetryOutcome.KeptCorrection, await queue.RetrySingleAsync(Record(row), TestContext.Current.CancellationToken));

        Assert.Equal("My fix.", Meta(row).CleanedTranscript);
        Assert.Equal(SessionStatus.Inserted, Meta(row).Status);
    }

    [Fact]
    public async Task Manual_retry_with_purged_audio_says_so_and_keeps_the_text()
    {
        var row = MakeRow(SessionStatus.Inserted, transcript: "only text", audio: false);
        using var queue = MakeQueue();
        Assert.Equal(RetryOutcome.AudioGoneKeptText, await queue.RetrySingleAsync(Record(row), TestContext.Current.CancellationToken));
        Assert.Equal(SessionStatus.Inserted, Meta(row).Status);
        Assert.Equal("only text", Meta(row).RawTranscript);
    }

    [Fact]
    public async Task Manual_retry_of_a_row_whose_details_are_held_open_does_not_call_the_audio_gone()
    {
        var row = MakeRow(SessionStatus.Failed, transcript: null);
        using var queue = MakeQueue();
        var record = Record(row);

        RetryOutcome outcome;
        using (WhisperJot.Core.Tests.Settings.Unreadable.Hold(WhisperJot.Core.Storage.FileLayout.MetaJson(row)))
        {
            outcome = await queue.RetrySingleAsync(record, TestContext.Current.CancellationToken);
        }

        Assert.Equal(RetryOutcome.TryAgainLater, outcome);
        Assert.Equal(0, Stub.CallCount);
        Assert.True(File.Exists(WhisperJot.Core.Storage.FileLayout.AudioPcm(row)));
    }

    [Fact]
    public async Task Manual_retry_of_a_row_a_newer_version_wrote_leaves_it_alone()
    {
        var row = MakeRow(SessionStatus.Failed, transcript: null);
        using var queue = MakeQueue();
        var record = Record(row);
        var metaPath = WhisperJot.Core.Storage.FileLayout.MetaJson(row);
        var newer = (await File.ReadAllTextAsync(metaPath, TestContext.Current.CancellationToken)).Replace("\"failed\"", "\"summarized\"", StringComparison.Ordinal);
        Assert.Contains("\"summarized\"", newer, StringComparison.Ordinal); // a status only a newer build knows
        await File.WriteAllTextAsync(metaPath, newer, TestContext.Current.CancellationToken);

        var outcome = await queue.RetrySingleAsync(record, TestContext.Current.CancellationToken);

        Assert.Equal(RetryOutcome.FromNewerVersion, outcome);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(newer, await File.ReadAllTextAsync(metaPath, TestContext.Current.CancellationToken));
    }

    [Theory]
    [InlineData("a complete transcript", null, RetryOutcome.FailedKeptText)]
    [InlineData("a longer partial one", SessionMeta.PartialTranscriptCode, RetryOutcome.FailedKeptText)]
    [InlineData("one", SessionMeta.PartialTranscriptCode, RetryOutcome.RecoveredPartly)]
    public async Task A_partial_retry_never_replaces_a_fuller_transcript(string stored, string? code, RetryOutcome expected)
    {
        var row = MakeRow(SessionStatus.Inserted, transcript: stored, code: code);
        Stub.Answer(row, () => new TranscriptionResult("two words", "Two words.", "stub", IsPartial: true));
        using var queue = MakeQueue();

        Assert.Equal(expected, await queue.RetrySingleAsync(Record(row), TestContext.Current.CancellationToken));
        Assert.Equal(expected == RetryOutcome.FailedKeptText ? stored : "two words", Meta(row).RawTranscript);
        Assert.Equal(code, Meta(row).ErrorCode);
    }

    [Fact]
    public async Task A_failed_manual_retry_never_costs_the_original_text()
    {
        var row = MakeRow(SessionStatus.Inserted, transcript: "keep me");
        Stub.Answer(row, Throws(Error(TranscriptionErrorKind.BadRequest, "nope")));
        using var queue = MakeQueue();

        Assert.Equal(RetryOutcome.FailedKeptText, await queue.RetrySingleAsync(Record(row), TestContext.Current.CancellationToken));

        Assert.Equal(SessionStatus.Inserted, Meta(row).Status);
        Assert.Equal("keep me", Meta(row).RawTranscript);
        Assert.Null(Meta(row).ErrorCode);
    }

    [Fact]
    public async Task Manual_retry_offline_queues_a_textless_row()
    {
        var row = MakeRow(SessionStatus.Failed, "bad_request");
        Stub.Answer(row, Throws(Error(TranscriptionErrorKind.Offline)));
        using var queue = MakeQueue();

        Assert.Equal(RetryOutcome.QueuedForNetwork, await queue.RetrySingleAsync(Record(row), TestContext.Current.CancellationToken));

        Assert.Equal(SessionStatus.QueuedForRetry, Meta(row).Status);
        Assert.Equal([DictationRecord.RecordId(Meta(row).Id)], Store.RetryableRecords().Select(r => r.Id));
    }

    [Fact]
    public async Task Manual_retry_of_an_older_interruption_hitting_auth_stays_manual()
    {
        var row = MakeRow(SessionStatus.QueuedForRetry, "recovered");
        Stub.Answer(row, Throws(Error(TranscriptionErrorKind.Auth)));
        using var queue = MakeQueue();

        Assert.Equal(RetryOutcome.Blocked, await queue.RetrySingleAsync(Record(row), TestContext.Current.CancellationToken));

        Assert.Equal(RecoveryTriage.RecoveredCode, Meta(row).ErrorCode);
        Assert.DoesNotContain(Store.RetryableRecords(["auth"]), r => PathEquals(r.Folder, row));
        await queue.DrainAsync(DrainTrigger.ApiKeyChanged, TestContext.Current.CancellationToken);
        Assert.Equal(1, Stub.CallCount);
    }

    [Fact]
    public async Task Manual_retry_refuses_a_row_still_being_transcribed()
    {
        var row = MakeRow(SessionStatus.Transcribing, transcript: "on its way", ageSeconds: -1);
        using var queue = MakeQueue();
        Assert.Equal(RetryOutcome.InFlight, await queue.RetrySingleAsync(Record(row), TestContext.Current.CancellationToken));
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(SessionStatus.Transcribing, Meta(row).Status);
    }

    [Fact]
    public async Task Manual_retry_refuses_the_active_sessions_folder()
    {
        var row = MakeRow(SessionStatus.Failed, "network");
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;
        queue.ActiveSessionFolder = () => row;

        Assert.Equal(RetryOutcome.InFlight, await queue.RetrySingleAsync(Record(row), token));
        Assert.Equal(0, Stub.CallCount);

        queue.ActiveSessionFolder = () => null;
        Assert.Equal(RetryOutcome.Recovered, await queue.RetrySingleAsync(Record(row), token));
    }

    [Fact]
    public async Task Transcription_success_is_reported_only_for_a_real_request()
    {
        MakeRow(SessionStatus.QueuedForRetry, "offline", ageSeconds: 900);
        MakeRow(SessionStatus.QueuedForRetry, "offline", transcript: "already had words", ageSeconds: 600);
        var failing = MakeRow(SessionStatus.Failed, "network", ageSeconds: 60);
        Stub.Answer(failing, Throws(Error(TranscriptionErrorKind.Network, "http_503")));
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;
        var successes = 0;
        queue.TranscriptionSucceeded += (_, _) => successes++;

        await queue.DrainAsync(cancellationToken: token);
        Assert.Equal(1, successes);

        await queue.RetrySingleAsync(Record(failing), token);
        Assert.Equal(1, successes);
        Stub.Answer(failing, () => new TranscriptionResult("a", "A.", "stub"));
        await queue.RetrySingleAsync(Record(failing), token);
        Assert.Equal(2, successes);
    }

    // MARK: Deletion and retention

    [Fact]
    public async Task A_row_deleted_mid_flight_stays_deleted()
    {
        var row = MakeRow(SessionStatus.QueuedForRetry);
        var id = DictationRecord.RecordId(Meta(row).Id);
        Stub.Answer(row, () =>
        {
            Store.Delete(id, removeFolder: true); // the user's Delete, landing while the upload is in flight
            return new TranscriptionResult("x", "x", "stub");
        });
        using var queue = MakeQueue();

        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Empty(Store.AllIdsForTesting());
    }

    [Fact]
    public async Task Manual_retry_of_a_deleted_row_is_quiet()
    {
        var row = MakeRow(SessionStatus.Failed, "network");
        var record = Record(row);
        Directory.Delete(row, recursive: true);
        using var queue = MakeQueue();
        Assert.Equal(RetryOutcome.Deleted, await queue.RetrySingleAsync(record, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task Never_keep_audio_purges_after_a_drain_succeeds()
    {
        RetentionDays = RetentionPolicy.NeverKeep;
        var row = MakeRow(SessionStatus.QueuedForRetry);
        using var queue = MakeQueue();
        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
        Assert.False(File.Exists(FileLayout.AudioPcm(row)));
    }

    [Fact]
    public async Task Retention_keeps_audio_when_not_never()
    {
        var row = MakeRow(SessionStatus.QueuedForRetry);
        using var queue = MakeQueue();
        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);
        Assert.True(File.Exists(FileLayout.AudioPcm(row)));
    }

    // MARK: Signals

    [Fact]
    public async Task The_network_coming_back_after_start_drains()
    {
        Network.Set(NetworkStatus.Offline);
        var row = MakeRow(SessionStatus.QueuedForRetry, "offline");
        using var queue = MakeQueue();
        Stub.AnswerAll(Throws(Error(TranscriptionErrorKind.Offline)));
        await queue.StartAsync(TestContext.Current.CancellationToken);
        Stub.AnswerAll(() => new TranscriptionResult("back", "Back.", "stub"));
        var drained = new TaskCompletionSource<int>();
        queue.Drained += (_, e) => drained.TrySetResult(e.Recovered);

        Network.Set(NetworkStatus.Online);

        Assert.Equal(1, await drained.Task.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken));
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task A_link_windows_cannot_vouch_for_still_drains_after_an_outage()
    {
        // Behind a VPN or proxy Windows can report local access for good; the
        // queue used to wait for "online" there and never sent anything.
        Network.Set(NetworkStatus.Offline);
        var row = MakeRow(SessionStatus.QueuedForRetry, "offline");
        using var queue = MakeQueue();
        Stub.AnswerAll(Throws(Error(TranscriptionErrorKind.Offline)));
        await queue.StartAsync(TestContext.Current.CancellationToken);
        Stub.AnswerAll(() => new TranscriptionResult("back", "Back.", "stub"));
        var drained = new TaskCompletionSource<int>();
        queue.Drained += (_, e) => drained.TrySetResult(e.Recovered);

        Network.Set(NetworkStatus.Unknown);

        Assert.Equal(1, await drained.Task.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken));
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task A_requested_drain_runs_in_the_background()
    {
        var row = MakeRow(SessionStatus.Failed, "auth");
        using var queue = MakeQueue();
        var drained = new TaskCompletionSource<int>();
        queue.Drained += (_, e) => drained.TrySetResult(e.Recovered);

        queue.RequestDrain(DrainTrigger.ApiKeyChanged);

        Assert.Equal(1, await drained.Task.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken));
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public void A_drain_requested_after_dispose_is_ignored()
    {
        var queue = MakeQueue();
        queue.Dispose();
        queue.RequestDrain(DrainTrigger.ApiKeyChanged);
        Assert.Equal(0, Stub.CallCount);
    }

    [Fact]
    public async Task The_network_coming_back_before_start_does_not_drain()
    {
        Network.Set(NetworkStatus.Offline);
        MakeRow(SessionStatus.QueuedForRetry, "offline");
        using var queue = MakeQueue();

        Network.Set(NetworkStatus.Online);
        await Task.Delay(50, TestContext.Current.CancellationToken);

        Assert.Equal(0, Stub.CallCount);
    }

    [Fact]
    public async Task A_trigger_arriving_during_a_drain_runs_after_it()
    {
        var authRow = MakeRow(SessionStatus.Failed, "auth", ageSeconds: 60);
        var queuedRow = MakeRow(SessionStatus.QueuedForRetry, ageSeconds: 900);
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;
        Task? keyChange = null;
        Stub.Answer(queuedRow, () =>
        {
            // The key gets fixed while the network drain is sending.
            keyChange = queue.DrainAsync(DrainTrigger.ApiKeyChanged, token);
            return new TranscriptionResult("q", "Q.", "stub");
        });

        await queue.DrainAsync(DrainTrigger.NetworkRestored, token);

        Assert.NotNull(keyChange);
        Assert.True(keyChange.IsCompleted, "the busy drain accepted the trigger and returned");
        Assert.Equal(SessionStatus.Recovered, Meta(authRow).Status);
    }

    [Fact]
    public async Task Manual_retry_while_draining_is_busy()
    {
        var row = MakeRow(SessionStatus.QueuedForRetry);
        using var queue = MakeQueue();
        var token = TestContext.Current.CancellationToken;
        RetryOutcome? during = null;
        Stub.Answer(row, () =>
        {
            during = queue.RetrySingleAsync(Record(row), token).GetAwaiter().GetResult();
            return new TranscriptionResult("x", "X.", "stub");
        });

        await queue.DrainAsync(cancellationToken: token);

        Assert.Equal(RetryOutcome.Busy, during);
    }

    [Theory]
    [InlineData(2026, 10, 1, 23, 50, 20, true)]
    [InlineData(2026, 10, 1, 23, 50, 5, false)]
    [InlineData(2026, 3, 8, 23, 50, 20, true)] // the day daylight saving starts
    public void The_quota_day_turns_over_at_Pacific_midnight(int year, int month, int day, int hour, int minute, int laterMinutes, bool newDay)
    {
        var pacific = TimeZoneInfo.FindSystemTimeZoneById("America/Los_Angeles");
        var local = new DateTime(year, month, day, hour, minute, 0, DateTimeKind.Unspecified);
        var last = new DateTimeOffset(local, pacific.GetUtcOffset(local));
        Assert.Equal(newDay, RetryQueue.IsNewQuotaDay(last, last.AddMinutes(laterMinutes)));
    }

    [Fact]
    public void Drain_triggers_open_the_right_walls()
    {
        Assert.Equal(["auth", "local_model", "network", "quota", "rate_limit", "timeout"], DrainTrigger.Launch.FailedCodes().Order());
        Assert.Equal(["local_model", "network", "rate_limit", "timeout"], DrainTrigger.NetworkRestored.FailedCodes().Order());
        Assert.Equal(["auth", "local_model", "model", "network", "quota", "rate_limit", "timeout"], DrainTrigger.ApiKeyChanged.FailedCodes().Order());
        Assert.Equal(["local_model", "model", "network", "rate_limit", "timeout"], DrainTrigger.TranscriptionConfigChanged.FailedCodes().Order());
        Assert.True(DrainTrigger.Launch.MayLiftQuota());
        Assert.True(DrainTrigger.ApiKeyChanged.MayLiftQuota());
        Assert.False(DrainTrigger.NetworkRestored.MayLiftQuota());
    }

    private static bool PathEquals(string a, string b) =>
        string.Equals(Path.GetFullPath(a), Path.GetFullPath(b), StringComparison.OrdinalIgnoreCase);
}

/// <summary>Crash recovery classifies like the queue.</summary>
public sealed class RecoveryScannerTests : RetryFixture
{
    private RecoveryScanner Scanner() => new(Store, Stub, () => RetentionDays, () => Chosen);

    [Theory]
    [InlineData(SessionStatus.Transcribing, false)]
    [InlineData(SessionStatus.Transcribing, true)]
    [InlineData(SessionStatus.QueuedForRetry, false)]
    [InlineData(SessionStatus.QueuedForRetry, true)]
    public async Task First_words_survive_a_refused_recovery_write(SessionStatus status, bool partial)
    {
        var token = TestContext.Current.CancellationToken;
        RetentionDays = RetentionPolicy.NeverKeep;
        var folder = MakeRow(status);
        var blocked = FileLayout.MetaJson(folder) + ".tmp";
        Directory.CreateDirectory(blocked);
        Stub.Answer(folder, () => new TranscriptionResult("first", "First.", "test", partial));
        using var queue = MakeQueue();
        await Scanner().ScanAndRecoverAsync(token);
        await queue.StartAsync(token);

        var visible = Assert.Single(Store.Records());
        Assert.Equal("First.", visible.DisplayText);
        Assert.Equal(SessionStatus.Recovered, visible.Status);
        Assert.Equal(partial, visible.IsPartial);
        Assert.Null(Meta(folder).RawTranscript);
        Assert.True(File.Exists(FileLayout.AudioPcm(folder)));

        var reopened = new HistoryStore(Layout);
        reopened.Reindex();
        Assert.Equal("First.", Assert.Single(reopened.Records()).DisplayText);
        await queue.DrainAsync(cancellationToken: token);
        Assert.Equal(1, Stub.CallCount);
        Directory.Delete(blocked);
        reopened.Reindex();
        Assert.Equal("First.", Meta(folder).CleanedTranscript);
        Assert.Equal(partial, Meta(folder).IsPartial);
    }

    [Fact]
    public async Task An_auth_failure_is_not_waiting_for_network()
    {
        var row = MakeRow(SessionStatus.Transcribing);
        Stub.AnswerAll(Throws(new TranscriptionException(TranscriptionErrorKind.Auth)));
        await Scanner().ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal(SessionStatus.Failed, Meta(row).Status);
        Assert.Equal("auth", Meta(row).ErrorCode);
    }

    [Fact]
    public async Task Corrupt_audio_is_unreadable()
    {
        var row = MakeRow(SessionStatus.Recording);
        Stub.AnswerAll(Throws(new InvalidDataException("0 bytes")));
        await Scanner().ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal(SessionStatus.Failed, Meta(row).Status);
        Assert.Equal("audio_unreadable", Meta(row).ErrorCode);
    }

    [Fact]
    public async Task A_transient_failure_queues()
    {
        var row = MakeRow(SessionStatus.Recorded);
        Stub.AnswerAll(Throws(new TranscriptionException(TranscriptionErrorKind.Offline)));
        await Scanner().ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal(SessionStatus.QueuedForRetry, Meta(row).Status);
        Assert.Equal("offline", Meta(row).ErrorCode);
    }

    [Fact]
    public async Task An_interrupted_recording_made_for_another_service_is_manual_only()
    {
        var row = MakeRow(SessionStatus.Recording, madeFor: TranscriptionProvider.Parakeet);
        await Scanner().ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal("recovered", Meta(row).ErrorCode);
    }

    [Fact]
    public async Task An_inaccessible_older_interruption_stays_manual_after_restart()
    {
        var token = TestContext.Current.CancellationToken;
        var older = MakeRow(SessionStatus.Recording, ageSeconds: 100);
        var newest = MakeRow(SessionStatus.Recording, ageSeconds: 10);
        var first = new RecoveryScanner(Store, Stub, () => RetentionDays, () => Chosen)
        {
            AudioAvailable = folder => folder == older ? null : FileLayout.HasAudio(folder),
        };
        await first.ScanAndRecoverAsync(token);
        Assert.Equal(SessionStatus.Recovered, Meta(newest).Status);
        Assert.Equal(RecoveryTriage.RecoveredCode, Meta(older).ErrorCode);
        await Scanner().ScanAndRecoverAsync(token);
        using var queue = MakeQueue();
        await queue.StartAsync(token);
        Assert.Equal(1, Stub.CallCount);
        Assert.Equal(SessionStatus.QueuedForRetry, Meta(older).Status);
        Assert.True(FileLayout.HasAudio(older));
    }

    [Fact]
    public async Task Older_interruptions_are_manual_only()
    {
        var older = MakeRow(SessionStatus.Recording, code: "engine_died", ageSeconds: 3600);
        MakeRow(SessionStatus.Recording, ageSeconds: 60);
        var recovered = 0;
        var scanner = Scanner();
        scanner.RecoveredLastDictation += (_, _) => recovered++;

        await scanner.ScanAndRecoverAsync(TestContext.Current.CancellationToken);

        Assert.Equal(1, Stub.CallCount);
        Assert.Equal(1, recovered);
        Assert.Equal("recovered", Meta(older).ErrorCode);
        Assert.Equal("engine_died", Meta(older).ErrorMessage);
        Assert.DoesNotContain(Store.RetryableRecords(DrainTrigger.Launch.FailedCodes()), r => r.Id == DictationRecord.RecordId(Meta(older).Id));
    }

    [Fact]
    public async Task A_live_session_started_after_launch_is_left_alone()
    {
        var live = MakeRow(SessionStatus.Recording, ageSeconds: -5);
        SessionMetaFile.Write(Meta(live) with { RunId = SessionMeta.CurrentRunId }, live);
        await Scanner().ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(SessionStatus.Recording, Meta(live).Status);
    }

    [Fact]
    public async Task Stored_words_are_recovered_without_audio()
    {
        RetentionDays = RetentionPolicy.NeverKeep;
        var row = MakeRow(SessionStatus.Transcribing, transcript: "already here", audio: false);
        await Scanner().ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task Missing_audio_without_words_fails_honestly()
    {
        var row = MakeRow(SessionStatus.Recording, audio: false);
        await Scanner().ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal("no_audio_file", Meta(row).ErrorCode);
    }

    [Fact]
    public async Task Never_keep_audio_purges_after_recovery()
    {
        RetentionDays = RetentionPolicy.NeverKeep;
        var row = MakeRow(SessionStatus.Transcribing);
        await Scanner().ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
        Assert.False(File.Exists(FileLayout.AudioPcm(row)));
    }

    [Fact]
    public async Task A_row_deleted_during_recovery_stays_deleted()
    {
        var row = MakeRow(SessionStatus.Transcribing);
        Stub.AnswerAll(() =>
        {
            Store.DeleteAll(removeFolders: true);
            return new TranscriptionResult("x", "x", "stub");
        });
        await Scanner().ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.False(Directory.Exists(row));
        Assert.Empty(Store.AllIdsForTesting());
    }
}
