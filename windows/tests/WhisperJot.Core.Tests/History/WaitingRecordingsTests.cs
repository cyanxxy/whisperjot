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
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Network;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;
using WhisperJot.Core.Tests.Session;

namespace WhisperJot.Core.Tests.History;

public sealed class WaitingRecordingsTests : RetryFixture
{
    private sealed class Switch(Action change) : ISpeechDetector
    {
        public Task<bool?> ContainsSpeechAsync(float[] samples, CancellationToken cancellationToken)
        {
            change();
            return Task.FromResult<bool?>(true);
        }
    }

    [Fact]
    public async Task Switch_during_detection_cannot_redirect_drain_recovery_or_retry()
    {
        var token = TestContext.Current.CancellationToken;
        Chosen = TranscriptionProvider.Parakeet;
        var local = new ScriptedTranscription();
        var router = new RoutingTranscriptionService(Stub, new Dictionary<TranscriptionProvider, ITranscriptionService> { { Chosen, local } });
        var gate = new SpeechGatedTranscriptionService(router, new Switch(() => Chosen = TranscriptionProvider.Gemini), () => true);
        using var q = new RetryQueue(Store, gate, Network, () => 7, () => Chosen, Clock);
        MakeRow(SessionStatus.QueuedForRetry, "offline", madeFor: Chosen);
        await q.DrainAsync(cancellationToken: token);
        Assert.Equal(0, Stub.CallCount);
        Chosen = TranscriptionProvider.Parakeet;
        MakeRow(SessionStatus.Transcribing, madeFor: Chosen);
        await new RecoveryScanner(Store, gate, () => 7, () => Chosen).ScanAndRecoverAsync(token);
        Assert.Equal(0, Stub.CallCount);
        Chosen = TranscriptionProvider.Parakeet;
        await q.RetrySingleAsync(Record(MakeRow(SessionStatus.Failed, "model", madeFor: Chosen)), token);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(3, local.CallCount);
    }

    [Fact]
    public async Task Failed_manual_retry_preserves_original_service()
    {
        var token = TestContext.Current.CancellationToken;
        using var q = MakeQueue();
        var f = MakeRow(SessionStatus.QueuedForRetry, "offline", madeFor: TranscriptionProvider.Parakeet);
        Stub.Answer(f, Throws(new TranscriptionException(TranscriptionErrorKind.Offline)));
        Assert.Equal(RetryOutcome.WaitingForOriginalService, await q.RetrySingleAsync(Record(f), token));
        Assert.Equal(TranscriptionProvider.Parakeet.StableId(), Meta(f).Provider);
        Stub.Answer(f, () => new TranscriptionResult("x", "x", "x"));
        await q.DrainAsync(cancellationToken: token);
        Assert.Equal(SessionStatus.QueuedForRetry, Meta(f).Status);
        Assert.Equal(1, Stub.CallCount);
    }

    [Theory]
    [InlineData(TranscriptionErrorKind.Network, null, 2)]
    [InlineData(TranscriptionErrorKind.Timeout, null, 2)]
    [InlineData(TranscriptionErrorKind.Network, "http_500", 1)]
    [InlineData(TranscriptionErrorKind.LocalModel, null, 1)]
    [InlineData(TranscriptionErrorKind.EmptyTranscript, null, 1)]
    public async Task Reconnect_retries_only_the_connection_failure(TranscriptionErrorKind kind, string? detail, int calls)
    {
        var token = TestContext.Current.CancellationToken;
        using var q = MakeQueue();
        var row = MakeRow(SessionStatus.QueuedForRetry, "offline");
        Stub.Answer(row, () =>
        {
            Stub.Answer(row, () => new TranscriptionResult("x", "x", "x"));
            Assert.True(q.DrainAsync(cancellationToken: token).IsCompletedSuccessfully);
            throw new TranscriptionException(kind, detail);
        });
        await q.StartAsync(token);
        Assert.Equal(calls, Stub.CallCount);
        Assert.Equal(calls == 2 ? SessionStatus.Recovered : SessionStatus.QueuedForRetry, Meta(row).Status);
    }

    [Fact]
    public void A_switch_does_not_redirect_a_dictation()
    {
        Chosen = TranscriptionProvider.Parakeet;
        var cloud = new ScriptedTranscription();
        var router = new RoutingTranscriptionService(cloud,
            new Dictionary<TranscriptionProvider, ITranscriptionService> { [Chosen] = Stub });
        using var harness = new CoordinatorHarness(transcriptionOverride: router, currentProvider: () => Chosen);
        harness.Handle(HotkeyIntent.Begin);
        Chosen = TranscriptionProvider.Gemini;
        harness.Handle(HotkeyIntent.Finalize);
        harness.Settle();
        Assert.Equal(0, cloud.CallCount);
        Assert.Equal(TranscriptionProvider.Parakeet.StableId(), harness.Updates[^1].Provider);
        Assert.Equal(1, Stub.CallCount);
    }

    [Fact]
    public async Task A_late_offline_row_catches_up_without_retrying_an_unrelated_failure()
    {
        var token = TestContext.Current.CancellationToken;
        using var queue = MakeQueue();
        var other = MakeRow(SessionStatus.QueuedForRetry, "offline");
        Stub.Answer(other, Throws(new TranscriptionException(TranscriptionErrorKind.LocalModel)));
        var cloud = new ScriptedTranscription();
        cloud.AnswerAll(() =>
        {
            Assert.True(queue.DrainAsync(cancellationToken: token).IsCompletedSuccessfully);
            throw new TranscriptionException(TranscriptionErrorKind.Offline);
        });
        var drained = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        queue.Drained += (_, e) => drained.TrySetResult(e.Recovered);
        using var harness = new CoordinatorHarness(transcriptionOverride: cloud, currentProvider: () => Chosen);
        harness.Coordinator.RetryQueue = queue;
        harness.Coordinator.SessionUpdated += (_, e) => Store.Upsert(e.Meta, e.Folder);
        harness.Handle(HotkeyIntent.Begin);
        var folder = harness.Coordinator.ActiveSessionFolder!;
        File.WriteAllBytes(FileLayout.AudioPcm(folder), [1, 2]);
        harness.Handle(HotkeyIntent.Finalize);
        harness.Settle();
        Assert.Equal(1, cloud.CallCount);
        Assert.Equal(1, await drained.Task.WaitAsync(TimeSpan.FromSeconds(3), token));
        Assert.Equal(SessionStatus.Recovered, Meta(folder).Status);
        Assert.Equal(1, Meta(other).RetryAttempts);
    }

    [Fact]
    public async Task Deadline_precedes_the_next_send()
    {
        var row = MakeRow(SessionStatus.QueuedForRetry, "offline");
        var token = TestContext.Current.CancellationToken;
        using var q = MakeQueue();
        Stub.Answer(row, Throws(new TranscriptionException(TranscriptionErrorKind.Timeout)));
        await q.DrainAsync(cancellationToken: token);
        Clock.Advance(RetryQueue.RetryWindow);
        await q.DrainAsync(cancellationToken: token);
        Assert.Equal(1, Stub.CallCount);
        Assert.Equal("retry_exhausted", Meta(row).ErrorCode);
    }

    [Theory]
    [InlineData(TranscriptionErrorKind.Offline)]
    [InlineData(TranscriptionErrorKind.Auth)]
    public async Task Retry_while_offline_or_walled_starts_a_new_day(TranscriptionErrorKind wall)
    {
        var token = TestContext.Current.CancellationToken;
        using var q = MakeQueue();
        var row = MakeRow(SessionStatus.QueuedForRetry, "offline");
        Store.Persist(Meta(row) with { FirstRetryAt = Clock.GetUtcNow() - (2 * RetryQueue.RetryWindow), RetryAttempts = 4 }, row);
        Stub.Answer(row, Throws(new TranscriptionException(wall)));
        await q.RetrySingleAsync(Record(row), token);
        Stub.Answer(row, () => new TranscriptionResult("x", "x", "x"));
        await q.DrainAsync(DrainTrigger.ApiKeyChanged, token);
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task Cancelled_retry_hands_off_pending_trigger()
    {
        var token = TestContext.Current.CancellationToken;
        using var source = CancellationTokenSource.CreateLinkedTokenSource(token);
        using var q = MakeQueue();
        MakeRow(SessionStatus.QueuedForRetry, "offline");
        var drained = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        q.Drained += (_, e) => drained.TrySetResult(e.Recovered);
        var manual = MakeRow(SessionStatus.Failed, "model");
        Stub.Answer(manual, () =>
        {
            Assert.True(q.DrainAsync(cancellationToken: token).IsCompletedSuccessfully);
            source.Cancel();
            throw new OperationCanceledException(source.Token);
        });
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => q.RetrySingleAsync(Record(manual), source.Token));
        Assert.Equal(1, await drained.Task.WaitAsync(TimeSpan.FromSeconds(3), token));
        Assert.Equal(2, Stub.CallCount);
        Assert.Empty(Store.RetryableRecords());
    }

    [Fact]
    public async Task Switch_back_during_settle()
    {
        var token = TestContext.Current.CancellationToken;
        using var q = MakeQueue();
        var row = MakeRow(SessionStatus.QueuedForRetry, "offline", madeFor: Chosen);
        Task? pending = null;
        using var changes = new ServiceSwitchDrain(() => Chosen, _ => true,
            trigger => pending = q.DrainAsync(trigger, token), Clock);
        q.SwitchDrain = changes;
        Chosen = TranscriptionProvider.Parakeet;
        changes.ServiceChanged();
        await q.DrainAsync(cancellationToken: token);
        Chosen = TranscriptionProvider.Gemini;
        changes.ServiceChanged();
        Assert.Null(pending);
        Assert.Equal(0, Stub.CallCount);
        Clock.Advance(ServiceSwitchDrain.Settle);
        Assert.NotNull(pending);
        await pending;
        Assert.Equal(SessionStatus.Recovered, Meta(row).Status);
    }

    [Fact]
    public async Task Offline_second_opinion()
    {
        var row = MakeRow(SessionStatus.Recovered, transcript: "kept");
        var token = TestContext.Current.CancellationToken;
        using var q = MakeQueue();
        Stub.Answer(row, Throws(new TranscriptionException(TranscriptionErrorKind.Offline)));
        var outcome = await q.RetrySingleAsync(Record(row), token);
        Assert.Equal(RetryOutcome.Offline, outcome);
        Assert.Contains("Press Retry", HistoryRowPresenter.OfflineNotice(outcome), StringComparison.Ordinal);
        Assert.DoesNotContain("will retry", HistoryRowPresenter.OfflineNotice(outcome), StringComparison.Ordinal);
        await q.DrainAsync(cancellationToken: token);
        Assert.Equal(1, Stub.CallCount);
        Assert.Empty(Store.RetryableRecords());
        Assert.Equal("kept", Meta(row).CleanedTranscript);
    }

    [Theory]
    [InlineData(NetworkStatus.Unknown, TranscriptionProvider.Gemini)]
    [InlineData(NetworkStatus.Offline, TranscriptionProvider.Parakeet)]
    public void Unknown_paths_and_local_models_still_transcribe(NetworkStatus status, TranscriptionProvider provider)
    {
        Network.Set(status);
        using var queue = MakeQueue();
        using var harness = new CoordinatorHarness(transcriptionOverride: Stub, currentProvider: () => provider);
        harness.Coordinator.RetryQueue = queue;
        harness.Handle(HotkeyIntent.Begin);
        harness.Handle(HotkeyIntent.Finalize);
        harness.Settle();
        Assert.Equal(1, Stub.CallCount);
    }

    [Fact]
    public void Known_offline_skips_the_cloud_upload()
    {
        Network.Set(NetworkStatus.Offline);
        using var q = MakeQueue();
        Stub.AnswerAll(Throws(new TranscriptionException(TranscriptionErrorKind.Offline)));
        using var h = new CoordinatorHarness(transcriptionOverride: Stub, currentProvider: () => Chosen);
        h.Coordinator.RetryQueue = q;
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(SessionStatus.QueuedForRetry, h.Updates[^1].Status);
    }
}
