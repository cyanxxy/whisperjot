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
using System.Text.Json;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Session;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

// Microsoft Learn, testing with FakeTimeProvider and cancellation in managed threads,
// checked 2026-12-26. Separate admission to a wait from actual wake and delivery.
public sealed class TimingVerificationTests
{
    private static readonly Uri Destination = new("https://fixture.invalid/transcribe");
    private const string More = """{"status":"requires_continuation","continuation_token":"t","steps":[{"type":"model_output","content":[{"type":"text","text":"first"}]}]}""";
    private const string Done = """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"last"}]}]}""";

    private static async Task<(int Prepared, int Handled, bool Returned)> RetryAsync(
        int elapsed, int waitSeconds, int wakeAfter, CancellationToken cancellationToken)
    {
        var clock = new FakeTimeProvider();
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.TooManyRequests, "{}", reply =>
            {
                reply.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(waitSeconds));
                clock.Advance(TimeSpan.FromMilliseconds(elapsed));
            })
            .Respond(HttpStatusCode.OK, "words");
        using var http = new HttpClient(handler);
        int prepared = 0;
        var engine = new EngineHttp(http, () =>
        {
            prepared++;
            return new Dictionary<string, string>(StringComparer.Ordinal);
        }, clock);
        var task = engine.PostAsync(Destination, new Multipart(), TimeSpan.FromSeconds(32), "fixture",
            static (_, _) => new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient),
            static (status, _) => status == 429, cancellationToken);
        clock.Advance(TimeSpan.FromMilliseconds(wakeAfter));
        try
        {
            var data = await task.WaitAsync(TimeSpan.FromSeconds(5), cancellationToken);
            Assert.Equal("words"u8.ToArray(), data);
            return (prepared, handler.Requests.Count, true);
        }
        catch (TranscriptionException e) when (e.Kind is TranscriptionErrorKind.RateLimitedTransient or TranscriptionErrorKind.Timeout)
        {
            if (prepared == 1)
            {
                Assert.Equal(TranscriptionErrorKind.RateLimitedTransient, e.Kind);
            }
            return (prepared, handler.Requests.Count, false);
        }
    }

    [Fact]
    public async Task Inline_wait_requires_space_for_the_next_request()
    {
        foreach (int elapsed in new[] { 0, 1000, 23999, 24000, 26999, 29000, 29999, 30000, 30001, 31000, 31999 })
        {
            for (int wait = 0; wait <= 9; wait++)
            {
                var result = await RetryAsync(elapsed, wait, wait * 1000, TestContext.Current.CancellationToken);
                bool allowed = wait <= 8 && elapsed + (wait * 1000) < 32000;
                Assert.Equal(allowed ? (2, 2, true) : (1, 1, false), result);
            }
        }
    }

    [Fact(Explicit = true)]
    public async Task A_late_wake_cannot_start_a_resend()
    {
        var errors = new List<string>();
        foreach (int wake in new[] { 1000, 2999, 3000, 3001, 4000, 60000 })
        {
            var result = await RetryAsync(29000, 1, wake, TestContext.Current.CancellationToken);
            if (result != (wake < 3000 ? (2, 2, true) : (1, 1, false)))
            {
                errors.Add($"{wake}ms: {result}");
            }
        }
        Assert.True(errors.Count == 0, $"wake: (prepared, handled, returned): {string.Join(", ", errors)}");
    }

    private static EngineTranscriptionService Service(ITranscriptionEngine engine, HttpClient http, TimeProvider clock)
    {
        var policy = new FakePolicySource();
        var dictionary = new FakeDictionary();
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "", clock), dictionary, policy, clock);
        return new EngineTranscriptionService(engine, new FakeEncoder(), cleanup, policy, dictionary, () => false, clock);
    }

    private sealed class ObservedService(ITranscriptionService inner) : ITranscriptionService
    {
        public TaskCompletionSource Ended { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public async Task<TranscriptionResult> TranscribeAsync(
            string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken)
        {
            try
            {
                return await inner.TranscribeAsync(pcmPath, duration, context, cancellationToken).ConfigureAwait(false);
            }
            finally
            {
                Ended.TrySetResult();
            }
        }
    }

    [Fact]
    public async Task Esc_during_the_rate_limit_wait_stops_the_upload()
    {
        foreach (int elapsed in new[] { 0, 1, 500, 999 })
        {
            var clock = new FakeTimeProvider();
            using var handler = new RecordingHandler()
                .Respond(HttpStatusCode.TooManyRequests, "{}", reply =>
                    reply.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(1)))
                .Respond(HttpStatusCode.OK, """{"text":"late"}""");
            using var http = new HttpClient(handler);
            var service = new ObservedService(Service(new OpenRouterEngine(http, () => null, time: clock), http, clock));
            using var h = new CoordinatorHarness(transcriptionOverride: service, currentProvider: () => TranscriptionProvider.OpenRouter);
            Assert.True(h.Handle(HotkeyIntent.Begin));
            h.Pump();
            string folder = h.Coordinator.ActiveSessionFolder!;
            await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[32000], TestContext.Current.CancellationToken);
            h.Handle(HotkeyIntent.Finalize);
            h.WaitUntil(() => handler.Requests.Count == 1);
            clock.Advance(TimeSpan.FromMilliseconds(elapsed));
            Assert.IsType<DictationState.Transcribing>(h.State);
            Assert.False(service.Ended.Task.IsCompleted);
            Assert.True(h.Handle(HotkeyIntent.Cancel));
            h.Pump();
            await service.Ended.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            clock.Advance(TimeSpan.FromSeconds(2));
            h.Pump();
            Assert.IsType<DictationState.Cancelled>(h.State);
            Assert.Null(h.Inserter.InsertedText);
            Assert.False(Directory.Exists(folder));
            Assert.Single(handler.Requests);
        }
    }

    [Fact]
    public async Task Silent_retry_and_empty_answer_recovery_each_use_a_new_budget()
    {
        var clock = new FakeTimeProvider();
        long started = clock.GetTimestamp();
        void Consume(HttpResponseMessage _) => clock.Advance(TimeSpan.FromSeconds(31));
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.ServiceUnavailable, "{}", Consume)
            .Respond(HttpStatusCode.OK, """{"text":""}""", Consume)
            .Respond(HttpStatusCode.OK, """{"text":"last"}""", Consume);
        using var http = new HttpClient(handler);
        var service = Service(new OpenAIEngine(http, () => null, time: clock), http, clock);
        var task = service.TranscribeAsync("fixture", TimeSpan.FromSeconds(8), DictationContext.Empty, TestContext.Current.CancellationToken);
        Assert.Single(handler.Requests);
        clock.Advance(TimeSpan.FromMilliseconds(500));
        var answer = await task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Equal("last", answer.RawTranscript);
        Assert.Equal(3, handler.Requests.Count);
        Assert.Equal(TimeSpan.FromMilliseconds(93500), clock.GetElapsedTime(started));
    }

    [Fact(Explicit = true)]
    public async Task Separate_hint_profiles_and_inline_attempts_can_compound_the_budget()
    {
        string? path = Environment.GetEnvironmentVariable("JOT_HINT_CASES");
        Assert.NotNull(path);
        var token = TestContext.Current.CancellationToken;
        await foreach (var line in File.ReadLinesAsync(path, token))
        {
            using var doc = JsonDocument.Parse(line);
            var item = doc.RootElement;
            if (item.GetProperty("group").GetString() == "bound")
            {
                var rounds = item.GetProperty("rounds");
                Assert.Equal(180, rounds.GetArrayLength());
                await CheckProfilesAsync(rounds, false, token);
                await CheckProfilesAsync(rounds, true, token);
                return;
            }
        }
        Assert.Fail("missing 180-request Gemini fixture");
    }

    private static async Task CheckProfilesAsync(JsonElement rounds, bool slowThrottle, CancellationToken cancellationToken)
    {
        var clock = new FakeTimeProvider();
        using var handler = new RecordingHandler();
        for (int i = 0; i < rounds.GetArrayLength(); i++)
        {
            var round = rounds[i];
            // 5 rounds of two sends each. Consume time only in the fifth
            // round so the continuation gate admits every earlier reply.
            bool slow = i % 10 == 9 || (slowThrottle && i % 10 == 8);
            handler.Respond((HttpStatusCode)round.GetProperty("status").GetInt32(), round.GetProperty("body").GetString()!,
                _ => clock.Advance(TimeSpan.FromSeconds(slow ? 31 : 0)));
        }
        var policy = new FakePolicySource();
        policy.Current = policy.Current with { Languages = new SpokenLanguages(["en"]), Mode = TranscriptionMode.Verbatim };
        var dictionary = new FakeDictionary();
        dictionary.Vocabulary.Add("Bound");
        var context = new DictationContext(ScreenTerms: ["Window"]);
        using var http = new HttpClient(handler);
        var client = new GeminiClient(http, () => "fixture", clock);
        var service = new GeminiTranscriptionService(
            client, new GeminiCleanupPass(client, dictionary, policy, clock), policy, dictionary, new FakeEncoder(), clock);
        long started = clock.GetTimestamp();
        var task = service.TranscribeAsync("fixture", TimeSpan.FromSeconds(8), context, cancellationToken);
        clock.Advance(TimeSpan.FromMilliseconds(500));
        try
        {
            var answer = await task.WaitAsync(TimeSpan.FromSeconds(5), cancellationToken);
            Assert.Equal("heard", answer.RawTranscript);
            Assert.Equal(180, handler.Requests.Count);
        }
        catch (TranscriptionException e) when (slowThrottle && e.Kind is TranscriptionErrorKind.Timeout or TranscriptionErrorKind.RateLimitedTransient)
        {
            // The late fifth round may be rejected before reaching the next profile.
        }
        var elapsed = clock.GetElapsedTime(started);
        if (!slowThrottle)
        {
            Assert.Equal(TimeSpan.FromMilliseconds(558500), elapsed);
        }
        Assert.True(elapsed <= TimeSpan.FromMilliseconds(576500),
            $"18 profiles at 32s each plus 500ms, measured {elapsed.TotalMilliseconds}ms over {handler.Requests.Count} sends");
    }

    private sealed class BufferedHandler(int at, bool final, Func<Task> signal) : HttpMessageHandler
    {
        public int Calls { get; private set; }
        public bool Signalled { get; private set; }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Calls++;
            if (Calls == at)
            {
                await signal().ConfigureAwait(false);
                Signalled = cancellationToken.IsCancellationRequested;
            }
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(Calls == 5 || (final && Calls == at) ? Done : More),
            };
        }
    }

    private static Task<EngineTranscript> SendAsync(HttpClient http, TimeProvider time, CancellationToken cancellationToken) =>
        new GeminiClient(http, () => "fixture", time).TranscribeInteractionAsync(
            FakeEncoder.Upload, "fixture", GeminiConfig.DefaultEndpoint, TranscriptionMode.Smart,
            [], [], TimeSpan.FromSeconds(32), cancellationToken);

    [Fact(Explicit = true)]
    public async Task Cancellation_before_a_buffered_reply_stops_new_continuations()
    {
        var errors = new List<string>();
        for (int at = 1; at <= 5; at++)
        {
            foreach (bool final in new[] { false, true })
            {
                using var caller = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
                using var handler = new BufferedHandler(at, final, caller.CancelAsync);
                using var http = new HttpClient(handler);
                bool returned = false;
                try
                {
                    _ = await SendAsync(http, new FakeTimeProvider(), caller.Token);
                    returned = true;
                }
                catch (OperationCanceledException) when (caller.IsCancellationRequested)
                {
                }
                Assert.True(handler.Signalled);
                if (returned || handler.Calls > at)
                {
                    errors.Add($"round={at} final={final} sent={handler.Calls} returned={returned}");
                }
            }
        }
        Assert.True(errors.Count == 0, $"{errors.Count}/10 returned or continued: {string.Join(", ", errors.Take(3))}");
    }

    [Fact]
    public async Task Cooperative_timeout_preserves_only_prior_words()
    {
        foreach (bool prior in new[] { false, true })
        {
            var clock = new FakeTimeProvider();
            using var handler = new RecordingHandler();
            if (prior)
            {
                handler.Respond(HttpStatusCode.OK, More, _ => clock.Advance(TimeSpan.FromSeconds(29)));
            }
            handler.Hang();
            using var http = new HttpClient(handler);
            await CheckExpiryAsync(http, clock, prior, TestContext.Current.CancellationToken);
            Assert.Equal(prior ? 2 : 1, handler.Requests.Count);
        }
    }

    private static async Task CheckExpiryAsync(HttpClient http, FakeTimeProvider clock, bool prior, CancellationToken cancellationToken)
    {
        var task = SendAsync(http, clock, cancellationToken);
        clock.Advance(TimeSpan.FromMilliseconds(prior ? 2999 : 31999));
        Assert.False(task.IsCompleted);
        clock.Advance(TimeSpan.FromMilliseconds(1));
        try
        {
            var result = await task.WaitAsync(TimeSpan.FromSeconds(5), cancellationToken);
            Assert.True(prior);
            Assert.Equal(new EngineTranscript("first", true), result);
        }
        catch (TranscriptionException e)
        {
            Assert.False(prior);
            Assert.Equal(TranscriptionErrorKind.Timeout, e.Kind);
        }
    }

    [Fact(Explicit = true)]
    public async Task Buffered_replies_at_or_after_expiry_cannot_add_words()
    {
        var errors = new List<string>();
        foreach (int at in new[] { 1, 2 })
        {
            foreach (int elapsed in new[] { 4999, 31999, 32000, 32001 })
            {
                var clock = new FakeTimeProvider();
                using var handler = new BufferedHandler(at, true, () =>
                {
                    clock.Advance(TimeSpan.FromMilliseconds(elapsed));
                    return Task.CompletedTask;
                });
                using var http = new HttpClient(handler);
                EngineTranscript? answer = null;
                try
                {
                    answer = await SendAsync(http, clock, TestContext.Current.CancellationToken);
                }
                catch (TranscriptionException e) when (e.Kind == TranscriptionErrorKind.Timeout)
                {
                    Assert.Equal(1, at);
                }
                bool late = elapsed >= 32000;
                Assert.Equal(late, handler.Signalled);
                var expected = late ? (at == 1 ? null : new EngineTranscript("first", true))
                    : new EngineTranscript(at == 1 ? "last" : "first last");
                if (answer != expected)
                {
                    errors.Add($"round={at} elapsed={elapsed} answer={answer}");
                }
            }
        }
        Assert.True(errors.Count == 0, string.Join(", ", errors));
    }
}
