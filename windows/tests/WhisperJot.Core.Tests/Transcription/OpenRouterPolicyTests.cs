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
using System.Net;
using System.Net.Http.Headers;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class OpenRouterPolicyTests
{
    private const string Success = """{"text":"Heard."}""";
    private const string NoTerms = """{"error":{"message":"The selected model does not support keyterms."}}""";
    private const string Private = """{"error":{"message":"PRIVATE_FIXTURE"}}""";
    private static readonly TimeSpan Deadline = TimeSpan.FromSeconds(32);
    private static readonly DictationContext Context = new(ScreenTerms: ["Kubernetes"]);

    private static EngineTranscriptionService Service(HttpClient http, TimeProvider time, OpenRouterEngine? engine = null)
    {
        var policy = new FakePolicySource();
        var dictionary = new FakeDictionary();
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "", time), dictionary, policy, time);
        engine ??= new OpenRouterEngine(http, () => "fixture", time: time, languages: () => new SpokenLanguages(["en"]));
        return new EngineTranscriptionService(engine, new FakeEncoder(), cleanup, policy, dictionary, () => false, time);
    }

    private static Task<TranscriptionResult> DictateAsync(EngineTranscriptionService service, CancellationToken cancellationToken) =>
        service.TranscribeAsync("fixture", TimeSpan.FromSeconds(8), Context, cancellationToken);

    private static IEnumerable<string> Fields(RecordingHandler handler) =>
        handler.Requests.Select(r => (r.BodyText.Contains("keyterms[]", StringComparison.Ordinal) ? "terms" : "")
            + (r.BodyText.Contains("name=\"language\"", StringComparison.Ordinal) ? "+language" : ""));

    [Theory]
    [InlineData("keyterms[0] is too long", "+language")]
    [InlineData("Unsupported language", "terms")]
    public async Task Named_refusals_drop_only_that_field_for_this_request(string message, string remaining)
    {
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.BadRequest, $$$"""{"error":{"message":"{{{message}}}"}}""")
            .Respond(HttpStatusCode.OK, Success)
            .Respond(HttpStatusCode.OK, Success);
        using var http = new HttpClient(handler);
        var service = Service(http, new FakeTimeProvider());
        var token = TestContext.Current.CancellationToken;
        await DictateAsync(service, token);
        await DictateAsync(service, token);
        Assert.Equal(["terms+language", remaining, "terms+language"], Fields(handler));
    }

    [Theory]
    [InlineData(400, 4)]
    [InlineData(403, 1)]
    [InlineData(404, 1)]
    [InlineData(413, 1)]
    [InlineData(415, 1)]
    [InlineData(418, 2)]
    [InlineData(422, 1)]
    [InlineData(502, 2)]
    public async Task The_service_has_one_bounded_retry_policy_and_never_exposes_echoes(int status, int count)
    {
        var time = new FakeTimeProvider();
        using var handler = new RecordingHandler();
        for (int i = 0; i < count; i++) { handler.Respond((HttpStatusCode)status, Private); }
        using var http = new HttpClient(handler);
        var log = new Log();
        var engine = new OpenRouterEngine(http, () => "PRIVATE_KEY", time: time, logger: log, languages: () => new SpokenLanguages(["en"]));
        var task = DictateAsync(Service(http, time, engine), TestContext.Current.CancellationToken);
        time.Advance(TimeSpan.FromMilliseconds(500));
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => task);
        Assert.Equal(count, handler.Requests.Count);
        if (status == 400) { Assert.Equal(["terms+language", "terms", "+language", ""], Fields(handler)); }
        if (status == 502) { Assert.Equal(["terms+language", "+language"], Fields(handler)); }
        if (status is 413 or 415) { Assert.True(AudioLimits.IsLimit(error)); }
        if (status == 418) { Assert.Contains("retrying once", log.Text, StringComparison.Ordinal); }
        var visible = $"{error.Detail} {FailureMapping.From(error)} {log.Text}";
        Assert.DoesNotContain("PRIVATE", visible, StringComparison.Ordinal);
        Assert.DoesNotContain("Kubernetes", visible, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(503, 4, 0, 4000)]
    [InlineData(429, -1, 2, 2000)]
    [InlineData(429, 3, 2, 3000)]
    [InlineData(429, 8, 0, 8000)]
    [InlineData(503, -1, 0, 500)]
    public async Task Header_precedence_controls_the_first_possible_resend(int status, int retry, int reset, int delay)
    {
        var time = new FakeTimeProvider();
        using var handler = new RecordingHandler()
            .Respond((HttpStatusCode)status, "{}", r =>
            {
                if (retry >= 0) { r.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(retry)); }
                var instant = time.GetUtcNow().AddSeconds(reset).ToUnixTimeMilliseconds();
                r.Headers.Add("X-RateLimit-Reset", instant.ToString(CultureInfo.InvariantCulture));
            })
            .Respond(HttpStatusCode.OK, Success);
        using var http = new HttpClient(handler);
        var task = DictateAsync(Service(http, time), TestContext.Current.CancellationToken);
        time.Advance(TimeSpan.FromMilliseconds(delay - 1));
        Assert.Single(handler.Requests);
        Assert.False(task.IsCompleted);
        time.Advance(TimeSpan.FromMilliseconds(1));
        Assert.Equal("Heard.", (await task).RawTranscript);
        Assert.Equal(2, handler.Requests.Count);
    }

    [Theory]
    [InlineData(2999, true)]
    [InlineData(3000, false)]
    [InlineData(3001, false)]
    public async Task A_resend_needs_positive_time_on_wake(int wake, bool permitted)
    {
        var time = new FakeTimeProvider();
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.ServiceUnavailable, "{}", r =>
            {
                time.Advance(TimeSpan.FromSeconds(29));
                r.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(1));
            })
            .Respond(HttpStatusCode.OK, Success);
        using var http = new HttpClient(handler);
        var task = DictateAsync(Service(http, time), TestContext.Current.CancellationToken);
        time.Advance(TimeSpan.FromMilliseconds(wake));
        if (permitted)
        {
            Assert.Equal("Heard.", (await task).RawTranscript);
            Assert.Equal(2, handler.Requests.Count);
        }
        else
        {
            var error = await Assert.ThrowsAsync<TranscriptionException>(() => task);
            Assert.NotNull(error.RetryNotBefore);
            Assert.Single(handler.Requests);
        }
    }

    [Theory]
    [InlineData(503, 502)]
    [InlineData(502, 503)]
    [InlineData(503, 503)]
    public async Task Server_waits_and_gateway_failures_spend_the_same_retry(int first, int second)
    {
        static void Configure(HttpResponseMessage reply) =>
            reply.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(4));
        var clock = new FakeTimeProvider();
        using var handler = new RecordingHandler()
            .Respond((HttpStatusCode)first, Private, Configure)
            .Respond((HttpStatusCode)second, Private, Configure)
            .Respond(HttpStatusCode.OK, Success);
        using var http = new HttpClient(handler);
        var task = DictateAsync(Service(http, clock), TestContext.Current.CancellationToken);
        clock.Advance(TimeSpan.FromSeconds(first == 503 ? 4 : 0.5));
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => task);
        Assert.Equal(second == 503 ? clock.GetUtcNow().AddSeconds(4) : null, error.RetryNotBefore);
        Assert.Equal(2, handler.Requests.Count);
    }

    [Fact]
    public async Task A_new_credential_during_an_overload_wait_revokes_the_resend()
    {
        var clock = new FakeTimeProvider();
        using var handler = new RecordingHandler().Respond(HttpStatusCode.ServiceUnavailable, "{}",
            r => r.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(2)));
        using var http = new HttpClient(handler);
        var settings = new SettingsSnapshot { TranscriptionProvider = TranscriptionProvider.OpenRouter };
        long generation = 1;
        var selection = TranscriptionSelection.Capture(settings, credentialVersion: _ => generation);
        var task = Service(http, clock).TranscribeAsync("fixture", TimeSpan.FromSeconds(1),
            Context with { Selection = selection }, TestContext.Current.CancellationToken);
        generation++;
        clock.Advance(TimeSpan.FromSeconds(2));
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => task);
        Assert.Equal(TranscriptionErrorKind.RetryManually, error.Kind);
        Assert.Single(handler.Requests);
    }

    [Theory]
    [InlineData(429, "false", 1, "manual_retry")]
    [InlineData(429, "true", 9, "retry_after")]
    [InlineData(503, "true", 9, "retry_after")]
    [InlineData(503, "true", 4, "model")]
    [InlineData(402, "true", 1, "account_action")]
    public async Task Only_recoverable_overloads_allow_a_short_inline_wait(int status, string allowed, int delay, string code)
    {
        var time = new FakeTimeProvider();
        var body = code == "model" ? """{"error":{"message":"No available provider meets routing requirements."}}""" : Private;
        using var handler = new RecordingHandler().Respond((HttpStatusCode)status, body, r =>
        {
            r.Headers.Add("X-Should-Retry", allowed);
            r.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(delay));
        });
        using var http = new HttpClient(handler);
        var task = DictateAsync(Service(http, time), TestContext.Current.CancellationToken);
        time.Advance(Deadline);
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => task);
        Assert.Equal(code, FailureMapping.From(error).ErrorCode);
        Assert.Single(handler.Requests);
    }

    [Theory]
    [InlineData("openrouter_workspace_budget", "workspace")]
    [InlineData("openrouter_guardrail_budget", "administrator")]
    [InlineData("openrouter_key_limit", "key")]
    public async Task Only_a_valid_future_UTC_budget_reset_permits_automatic_replay(string source, string label)
    {
        var when = new DateTimeOffset(2027, 1, 4, 0, 0, 0, TimeSpan.Zero);
        foreach (var instant in new[] { "2027-01-04T00:00:00Z", "2027-01-04T00:00:00.000+00:00", "2027-02-31T00:00:00Z",
            "2027-01-04T00:00:00ZjunkZ", "2027-01-04T00:00:00", "2027-01-04T00:00:00+01:00", "1999-01-01T00:00:00Z", "invalid" })
        {
            var body = $$$$"""{"error":{"metadata":{"limit_source":"{{{{source}}}}","resets_at":"{{{{instant}}}}"}}}""";
            using var handler = new RecordingHandler().Respond(HttpStatusCode.Forbidden, body,
                r => r.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(1)));
            using var http = new HttpClient(handler);
            var service = Service(http, new FakeTimeProvider(when.AddSeconds(-1)));
            var error = await Assert.ThrowsAsync<TranscriptionException>(() => DictateAsync(service, TestContext.Current.CancellationToken));
            var mapping = FailureMapping.From(error);
            bool valid = instant is "2027-01-04T00:00:00Z" or "2027-01-04T00:00:00.000+00:00";
            Assert.Equal(valid ? when : null, error.RetryNotBefore);
            Assert.Equal(valid ? "retry_after" : "account_action", mapping.ErrorCode);
            Assert.Contains(label, mapping.Detail, StringComparison.Ordinal);
            Assert.Single(handler.Requests);
        }
    }

    [Fact]
    public async Task Refusals_are_committed_only_for_an_accepted_fallback_on_the_same_model_and_credential()
    {
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.BadRequest, NoTerms)
            .Respond(HttpStatusCode.Unauthorized)
            .Respond(HttpStatusCode.BadRequest, NoTerms)
            .Respond(HttpStatusCode.OK, """{"text":""}""")
            .Respond(HttpStatusCode.OK, """{"text":""}""")
            .Respond(HttpStatusCode.BadRequest, NoTerms)
            .Respond(HttpStatusCode.OK, Success)
            .Respond(HttpStatusCode.OK, Success)
            .Respond(HttpStatusCode.OK, Success)
            .Respond(HttpStatusCode.OK, Success);
        using var http = new HttpClient(handler);
        var service = Service(http, new FakeTimeProvider());
        var token = TestContext.Current.CancellationToken;
        var settings = new SettingsSnapshot { TranscriptionProvider = TranscriptionProvider.OpenRouter, SpokenLanguageCodes = ["en"] };
        long generation = 1;
        Task<TranscriptionResult> SendAsync(string slug, CancellationToken ct)
        {
            var selected = settings.WithModelOverride(TranscriptionProvider.OpenRouter, slug);
            var selection = TranscriptionSelection.Capture(selected, credentialVersion: _ => generation);
            return service.TranscribeAsync("fixture", TimeSpan.FromSeconds(1), Context with { Selection = selection }, ct);
        }

        const string model = "openai/gpt-transcribe";
        var auth = await Assert.ThrowsAsync<TranscriptionException>(() => SendAsync(model, token));
        Assert.Equal(TranscriptionErrorKind.Auth, auth.Kind);
        var silence = await Assert.ThrowsAsync<TranscriptionException>(() => SendAsync(model, token));
        Assert.Equal(TranscriptionErrorKind.EmptyTranscript, silence.Kind);
        Assert.Equal(model, (await SendAsync(model, token)).ModelId);
        await SendAsync(model, token);
        await SendAsync("x-ai/grok-stt-2.0", token);
        generation++;
        await SendAsync(model, token);
        Assert.Equal(["terms+language", "+language", "terms+language", "+language", "+language",
            "terms+language", "+language", "+language", "terms+language", "terms+language"], Fields(handler));
    }

    [Fact]
    public async Task A_new_standalone_key_does_not_inherit_the_previous_refusal()
    {
        var time = new FakeTimeProvider();
        string key = "first";
        string slug = "private/model";
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.BadRequest, NoTerms, _ => slug = "vendor/next:free")
            .Respond(HttpStatusCode.OK, Success)
            .Respond(HttpStatusCode.OK, Success);
        using var http = new HttpClient(handler);
        var service = Service(http, time, new OpenRouterEngine(http, () => key, () => slug, time));
        var token = TestContext.Current.CancellationToken;
        Assert.Equal("private/model", (await DictateAsync(service, token)).ModelId);
        Assert.All(handler.Requests, request => Assert.Contains("private/model", request.BodyText, StringComparison.Ordinal));
        key = "second";
        slug = "private/model";
        await DictateAsync(service, token);
        Assert.Equal(["terms", "", "terms"], Fields(handler));
        Assert.Equal("Bearer second", handler.Requests[2].Headers["Authorization"]);
    }

    [Theory]
    [InlineData(":batch")]
    [InlineData(":BATCH")]
    public async Task A_saved_batch_pin_cannot_fall_back_to_the_default(string suffix)
    {
        var slug = "mistralai/voxtral-mini-transcribe-3-1" + suffix;
        using var handler = new RecordingHandler();
        using var http = new HttpClient(handler);
        var engine = new OpenRouterEngine(http, () => "fixture", () => slug, new FakeTimeProvider());
        var error = await Assert.ThrowsAsync<TranscriptionException>(() =>
            engine.TranscribeAsync(FakeEncoder.Upload, [], Deadline, TestContext.Current.CancellationToken));
        Assert.Equal(TranscriptionErrorKind.ModelUnavailable, error.Kind);
        Assert.Equal(slug, error.Model);
        Assert.Empty(handler.Requests);
    }

    [Fact]
    public async Task Credential_errors_are_local_and_even_indirect_roles_must_be_boolean()
    {
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.Unauthorized, Private)
            .Respond(HttpStatusCode.OK, """{"data":{"is_management_key":false,"is_provisioning_key":true}}""")
            .Respond(HttpStatusCode.OK, """{"data":{"is_management_key":0,"is_provisioning_key":false}}""")
            .Respond(HttpStatusCode.OK, """{"data":{"is_provisioning_key":false}}""");
        using var http = new HttpClient(handler);
        var engine = new OpenRouterEngine(http, () => "fixture", time: new FakeTimeProvider());
        var token = TestContext.Current.CancellationToken;
        var empty = new OpenRouterEngine(http, () => " ", time: new FakeTimeProvider());
        Assert.IsType<KeyCheck.Rejected>(await empty.ValidateKeyAsync(token));
        Assert.Empty(handler.Requests);
        var rejected = Assert.IsType<KeyCheck.Rejected>(await engine.ValidateKeyAsync(token));
        Assert.DoesNotContain("PRIVATE", rejected.Message, StringComparison.Ordinal);
        Assert.Equal<KeyCheck>(new KeyCheck.Rejected("Use a standard OpenRouter API key."), await engine.ValidateKeyAsync(token));
        Assert.IsType<KeyCheck.Unreachable>(await engine.ValidateKeyAsync(token));
        Assert.IsType<KeyCheck.Valid>(await engine.ValidateKeyAsync(token));
        Assert.All(handler.Requests, request =>
        {
            Assert.Equal(HttpMethod.Get, request.Method);
            Assert.Equal("Bearer fixture", request.Headers["Authorization"]);
            Assert.Empty(request.Body);
        });
    }

    [Fact]
    public async Task Incomplete_error_envelopes_cannot_disable_future_terms()
    {
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.BadRequest, NoTerms + "garbage")
            .Respond(HttpStatusCode.OK, Success)
            .Respond(HttpStatusCode.OK, Success);
        using var http = new HttpClient(handler);
        var service = Service(http, new FakeTimeProvider());
        await DictateAsync(service, TestContext.Current.CancellationToken);
        await DictateAsync(service, TestContext.Current.CancellationToken);
        Assert.Equal(["terms+language", "terms", "terms+language"], Fields(handler));
    }

    [Fact]
    public async Task A_malformed_wire_string_cannot_escape_or_turn_an_error_into_complete_words()
    {
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.OK, """{"text":"\uD800"}""")
            .Respond(HttpStatusCode.OK, """{"text":"partial","error":{"message":"PRIVATE_FIXTURE"}}""")
            .Respond(HttpStatusCode.Forbidden, """{"error":{"message":"\uD800","metadata":{"limit_source":"\uD800"}}}""");
        using var http = new HttpClient(handler);
        var clock = new FakeTimeProvider();
        var service = Service(http, clock);
        var token = TestContext.Current.CancellationToken;
        var task = DictateAsync(service, token);
        clock.Advance(TimeSpan.FromMilliseconds(500));
        Assert.Equal(TranscriptionErrorKind.Network, (await Assert.ThrowsAsync<TranscriptionException>(() => task)).Kind);
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => DictateAsync(service, token));
        Assert.Equal(TranscriptionErrorKind.ModelUnavailable, error.Kind);
        Assert.Null(error.Detail);
        Assert.Equal(3, handler.Requests.Count);
    }

    [Fact]
    public void The_catalog_keeps_the_first_curated_entry_and_rejects_error_envelopes()
    {
        var models = OpenRouterApi.Catalog("""
            {"data":[null,{"id":"openai/gpt-transcribe"},{"id":"openai/gpt-transcribe","name":"duplicate"},
              {"id":"elevenlabs/scribe-v3"},{"id":"unknown/model"},{"id":"openai/gpt-transcribe:batch"}]}
            """u8);
        Assert.Equal(new OpenRouterModel("openai/gpt-transcribe", "openai/gpt-transcribe"), Assert.Single(models));
        Assert.Empty(OpenRouterApi.Catalog("""{"error":{},"data":[{"id":"openai/gpt-transcribe"}]}"""u8));
    }

    [Fact]
    public void The_multipart_limit_leaves_headroom_for_the_form()
    {
        AudioLimits.CheckUpload(26_148_864, TranscriptionProvider.OpenRouter);
        Assert.Throws<TranscriptionException>(() => AudioLimits.CheckUpload(26_148_865, TranscriptionProvider.OpenRouter));
    }

    private sealed class Log : ILogger<OpenRouterEngine>
    {
        public string Text { get; private set; } = "";
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel logLevel) => true;
        void ILogger.Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
            => Text += formatter(state, exception);
    }
}
