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

using System.Net;
using System.Net.Http.Headers;
using WhisperJot.Core.History;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Transcription;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.History;

public sealed class TranscriptionTargetTests : RetryFixture
{
    private SettingsSnapshot _settings = new();

    private TranscriptionSelection Capture() => TranscriptionSelection.Capture(_settings, currentSettings: () => _settings);

    private RetryQueue Queue(ITranscriptionService? service = null) =>
        new(Store, service ?? Stub, Network, () => RetentionDays, () => _settings.TranscriptionProvider, Clock)
        {
            CurrentSelection = Capture,
        };

    private string BoundRow(SessionStatus status, string? code = null)
    {
        var folder = MakeRow(status, code);
        Assert.True(Store.Persist(Meta(folder).Bind(Capture()), folder));
        return folder;
    }

    private static SettingsSnapshot Choice(TranscriptionProvider provider, string target) => new()
    {
        TranscriptionProvider = provider,
        EndpointOverride = provider == TranscriptionProvider.Gemini ? $"https://{target}.example/private" : null,
        MicrosoftResource = target,
        ModelOverrides = new Dictionary<string, string>(StringComparer.Ordinal) { ["openRouter"] = $"vendor/{target}" },
    };

    [Theory]
    [InlineData(TranscriptionProvider.Gemini)]
    [InlineData(TranscriptionProvider.Microsoft)]
    [InlineData(TranscriptionProvider.OpenRouter)]
    public async Task Queued_and_interrupted_recordings_wait_for_the_original_destination(TranscriptionProvider provider)
    {
        var token = TestContext.Current.CancellationToken;
        _settings = Choice(provider, "first");
        string queued = BoundRow(SessionStatus.QueuedForRetry, "offline");
        string crash = BoundRow(SessionStatus.Transcribing);
        _settings = Choice(provider, "second");
        var scanner = new RecoveryScanner(new HistoryStore(Layout), Stub, () => 7, () => provider)
        {
            CurrentSelection = Capture,
            Time = Clock,
        };
        await scanner.ScanAndRecoverAsync(token);
        using var queue = Queue();
        await queue.StartAsync(token);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal("waiting_model", Meta(crash).ErrorCode);
        _settings = Choice(provider, "first");
        await queue.DrainAsync(DrainTrigger.TranscriptionConfigChanged, token);
        Assert.Equal(2, Stub.CallCount);
        Assert.Equal(SessionStatus.Recovered, Meta(queued).Status);
        Assert.Equal(SessionStatus.Recovered, Meta(crash).Status);
    }

    [Theory]
    [InlineData(TranscriptionErrorKind.Offline)]
    [InlineData(TranscriptionErrorKind.Auth)]
    [InlineData(TranscriptionErrorKind.Network)]
    [InlineData(TranscriptionErrorKind.RateLimitedTransient)]
    [InlineData(TranscriptionErrorKind.RateLimitedDaily)]
    public async Task A_failed_one_time_switch_cannot_reauthorize_a_manual_only_row(TranscriptionErrorKind failure)
    {
        var token = TestContext.Current.CancellationToken;
        _settings = Choice(TranscriptionProvider.OpenRouter, "first");
        string folder = BoundRow(SessionStatus.QueuedForRetry, "recovered");
        Assert.True(Store.Persist(Meta(folder) with { RetryAttempts = 4, FirstRetryAt = Clock.GetUtcNow() }, folder));
        var original = await File.ReadAllTextAsync(FileLayout.MetaJson(folder), token);
        using var queue = Queue();
        _settings = Choice(TranscriptionProvider.OpenRouter, "second");
        Stub.AnswerAll(Throws(new TranscriptionException(failure)));
        await queue.RetrySingleAsync(Record(folder), token);
        Assert.Equal("vendor/second", Stub.SeenContext?.Selection?.ModelId);
        Assert.Equal(original, await File.ReadAllTextAsync(FileLayout.MetaJson(folder), token));
        _settings = Choice(TranscriptionProvider.OpenRouter, "first");
        foreach (var trigger in Enum.GetValues<DrainTrigger>())
        {
            await queue.DrainAsync(trigger, token);
        }
        Assert.Equal(1, Stub.CallCount);
        _settings = Choice(TranscriptionProvider.OpenRouter, "second");
        Stub.AnswerAll(() => new TranscriptionResult("ok", "ok", "vendor/second"));
        Assert.Equal(RetryOutcome.Recovered, await queue.RetrySingleAsync(Record(folder), token));
        Assert.Equal("vendor/second", Meta(folder).RequestedModel);
    }

    [Fact]
    public async Task A_saved_wait_survives_relaunch_with_millisecond_precision()
    {
        var token = TestContext.Current.CancellationToken;
        var folder = BoundRow(SessionStatus.QueuedForRetry, "offline");
        var wait = TimeSpan.FromMilliseconds(121_625);
        var allowed = Clock.GetUtcNow() + wait;
        Stub.AnswerAll(Throws(new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient) { RetryNotBefore = allowed }));
        using (var queue = Queue())
        {
            await queue.DrainAsync(cancellationToken: token);
        }
        Assert.Equal(allowed, Meta(folder).RetryNotBefore);
        Store.Reindex();
        using var restarted = Queue();
        Stub.AnswerAll(() => new TranscriptionResult("ok", "ok", "model"));
        Clock.Advance(wait - TimeSpan.FromMilliseconds(1));
        foreach (var trigger in Enum.GetValues<DrainTrigger>())
        {
            await restarted.DrainAsync(trigger, token);
        }
        Assert.Equal(1, Stub.CallCount);
        Clock.Advance(TimeSpan.FromMilliseconds(1));
        await restarted.DrainAsync(cancellationToken: token);
        Assert.Equal(2, Stub.CallCount);
        Assert.Null(Meta(folder).RetryNotBefore);
        Assert.Equal(SessionStatus.Recovered, Meta(folder).Status);
    }

    [Theory]
    [InlineData(TranscriptionErrorKind.AccountAction, "account_action")]
    [InlineData(TranscriptionErrorKind.RateLimitedDaily, "quota")]
    public async Task Relaunch_does_not_reset_a_daily_or_billing_failure(TranscriptionErrorKind kind, string code)
    {
        var token = TestContext.Current.CancellationToken;
        var folder = BoundRow(SessionStatus.QueuedForRetry, "offline");
        Stub.AnswerAll(Throws(new TranscriptionException(kind)));
        using var queue = Queue();
        await queue.DrainAsync(cancellationToken: token);
        Assert.Equal(code, Meta(folder).ErrorCode);
        using var restart = Queue();
        await restart.StartAsync(token);
        await restart.DrainAsync(cancellationToken: token);
        Assert.Equal(1, Stub.CallCount);
        Stub.AnswerAll(() => new TranscriptionResult("ok", "ok", "model"));
        Clock.Advance(TimeSpan.FromDays(1));
        await restart.DrainAsync(cancellationToken: token);
        Assert.Equal(kind == TranscriptionErrorKind.AccountAction ? 1 : 2, Stub.CallCount);
        await restart.DrainAsync(DrainTrigger.ApiKeyChanged, token);
        Assert.Equal(2, Stub.CallCount);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task Automatic_local_recovery_needs_both_tone_permissions(bool allowedAtCapture, bool sameGateway)
    {
        var token = TestContext.Current.CancellationToken;
        _settings = new SettingsSnapshot { TranscriptionProvider = TranscriptionProvider.Gguf, SmartCleanupPass = allowedAtCapture };
        var folder = BoundRow(SessionStatus.QueuedForRetry, "offline");
        _settings = _settings with { SmartCleanupPass = true, EndpointOverride = sameGateway ? null : "https://gateway.example" };
        using var handler = new RecordingHandler().Respond(HttpStatusCode.OK, """{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Hello."}]}}]}""");
        using var http = new HttpClient(handler);
        var policy = new FakePolicySource { Current = _settings.TranscriptionPolicy };
        var dictionary = new FakeDictionary();
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "fixture", Clock), dictionary, policy, Clock);
        var service = new EngineTranscriptionService(new FakeEngine().Answer("hello"), new FakeEncoder(),
            cleanup, policy, dictionary, () => true, Clock);
        using var queue = Queue(service);
        await queue.DrainAsync(cancellationToken: token);
        Assert.Equal(allowedAtCapture && sameGateway ? 1 : 0, handler.Requests.Count);
        Assert.Equal("hello", Meta(folder).RawTranscript);
        Assert.Equal(SessionStatus.Recovered, Meta(folder).Status);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task A_changed_credential_cannot_reach_an_inline_resend(bool explicitlyForbidden)
    {
        using var handler = new RecordingHandler();
        long generation = 0;
        handler.Respond(HttpStatusCode.TooManyRequests, "{}", reply =>
        {
            reply.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.Zero);
            if (explicitlyForbidden)
            {
                reply.Headers.Add("X-Should-Retry", "false");
            }
            else
            {
                generation++;
            }
        });
        using var http = new HttpClient(handler);
        var choice = TranscriptionSelection.Capture(Choice(TranscriptionProvider.OpenRouter, "model"), credentialVersion: _ => generation);
        var engine = new OpenRouterEngine(http, () => "fixture", time: Clock).ForRequest(choice);
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => engine.TranscribeAsync(
            FakeEncoder.Upload, [], TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken));
        Assert.Equal(TranscriptionErrorKind.RetryManually, error.Kind);
        Assert.Single(handler.Requests);
    }

    [Fact]
    public void The_speech_client_cannot_follow_a_redirect_with_private_headers()
    {
        using var handler = ProviderHttp.CreateHandler();
        Assert.False(handler.AllowAutoRedirect);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public async Task Incomplete_PCM_samples_do_not_leave_an_interrupted_recording_in_flight(int bytes)
    {
        var token = TestContext.Current.CancellationToken;
        var folder = BoundRow(SessionStatus.Recording);
        await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[bytes], token);
        var scanner = new RecoveryScanner(Store, Stub, () => 7, () => Chosen) { CurrentSelection = Capture };
        await scanner.ScanAndRecoverAsync(token);
        await scanner.ScanAndRecoverAsync(token);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(SessionStatus.Failed, Meta(folder).Status);
        Assert.Equal(RecoveryTriage.NoAudioCode, Meta(folder).ErrorCode);
    }

    [Theory]
    [InlineData(TranscriptionErrorKind.RateLimitedTransient)]
    [InlineData(TranscriptionErrorKind.RetryManually)]
    [InlineData(TranscriptionErrorKind.AccountAction)]
    public async Task A_failed_restriction_write_blocks_automatic_upload_after_restart(TranscriptionErrorKind kind)
    {
        var token = TestContext.Current.CancellationToken;
        var folder = BoundRow(SessionStatus.QueuedForRetry, "offline");
        Directory.CreateDirectory(FileLayout.MetaJson(folder) + ".tmp");
        Stub.AnswerAll(Throws(new TranscriptionException(kind)
        {
            RetryNotBefore = kind == TranscriptionErrorKind.RateLimitedTransient ? Clock.GetUtcNow().AddHours(1) : null,
        }));
        using (var first = Queue())
        {
            await first.DrainAsync(cancellationToken: token);
        }
        Directory.Delete(FileLayout.MetaJson(folder) + ".tmp");
        Store.Reindex();
        using var next = Queue();
        await next.StartAsync(token);
        await next.DrainAsync(cancellationToken: token);
        Assert.Equal(1, Stub.CallCount);
        Assert.Equal("manual_retry", Meta(folder).ErrorCode);
        Assert.True(File.Exists(FileLayout.AudioPcm(folder)));
    }

    private sealed class DeleteAfterEncoding(Action delete) : IAudioEncoder
    {
        public Task<AudioUpload> EncodeAsync(string pcmPath, CancellationToken cancellationToken)
        {
            delete();
            return Task.FromResult(FakeEncoder.Upload);
        }
    }

    [Fact]
    public async Task A_recording_deleted_during_encoding_is_not_sent()
    {
        var folder = BoundRow(SessionStatus.QueuedForRetry, "offline");
        var row = Record(folder);
        using var handler = new RecordingHandler();
        using var http = new HttpClient(handler);
        var client = new GeminiClient(http, () => "fixture", Clock);
        var dictionary = new FakeDictionary();
        var policy = new FakePolicySource();
        var service = new GeminiTranscriptionService(client, new GeminiCleanupPass(client, dictionary, policy, Clock),
            policy, dictionary, new DeleteAfterEncoding(() => Store.Delete(row.Id, true)), Clock);
        using var queue = Queue(service);
        await queue.DrainAsync(cancellationToken: TestContext.Current.CancellationToken);
        Assert.Empty(handler.Requests);
        Assert.False(Directory.Exists(folder));
        Assert.Null(Store.Find(row.Id));
    }

    [Theory]
    [InlineData(HttpStatusCode.Redirect)]
    [InlineData(HttpStatusCode.TemporaryRedirect)]
    [InlineData(HttpStatusCode.PermanentRedirect)]
    public async Task A_redirect_cannot_authorize_another_request(HttpStatusCode status)
    {
        var token = TestContext.Current.CancellationToken;
        using var handler = new RecordingHandler().Respond(status, "{}", r => r.Headers.Location = new Uri("https://elsewhere.invalid"))
            .Respond(HttpStatusCode.OK, """{"text":"unexpected"}""");
        using var http = new HttpClient(handler);
        var engine = new OpenAIEngine(http, () => "fixture", time: Clock);
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => engine.TranscribeAsync(
            FakeEncoder.Upload, [], TimeSpan.FromSeconds(30), token));
        Assert.Equal(TranscriptionErrorKind.RetryManually, error.Kind);
        Assert.Single(handler.Requests);
    }
}
