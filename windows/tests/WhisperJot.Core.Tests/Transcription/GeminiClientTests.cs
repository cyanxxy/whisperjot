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
using System.Net.Sockets;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Network;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class GeminiClientTests : IDisposable
{
    private const string Completed = """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"Hello."}]}]}""";

    private readonly RecordingHandler _handler = new();
    private readonly FakeTimeProvider _time = new();
    private readonly FakeNetwork _network = new();

    private GeminiClient Client(string? key = "secret-key") => new(new HttpClient(_handler), () => key, _time, network: _network);

    private static readonly Uri Endpoint = GeminiConfig.DefaultEndpoint;

    public void Dispose() => _handler.Dispose();

    // MARK: Request shapes, from GeminiClient.swift and the API reference.

    [Fact]
    public void Interactions_body_has_the_documented_shape()
    {
        var body = JsonNode.Parse(GeminiClient.BuildInteractionsBody(FakeEncoder.Upload, "gemini-transcribe-1", TranscriptionMode.Smart, ["Kubernetes"], []));

        var expected = JsonNode.Parse("""
            {"model":"gemini-transcribe-1","store":false,
             "input":[{"type":"audio","mime_type":"audio/wav","data":"AQIDBA=="}],
             "generation_config":{"transcription_config":{"mode":"smart","custom_vocabulary":["Kubernetes"]}}}
            """);
        Assert.True(JsonNode.DeepEquals(expected, body), body?.ToJsonString());
    }

    [Fact]
    public void Verbatim_without_vocabulary_omits_the_generation_config()
    {
        var body = JsonNode.Parse(GeminiClient.BuildInteractionsBody(FakeEncoder.Upload, "m", TranscriptionMode.Verbatim, [], []))?.AsObject();

        Assert.NotNull(body);
        Assert.False(body.ContainsKey("generation_config"));
    }

    [Theory]
    [InlineData("gemini-2.5-flash-lite", """{"temperature":0,"thinkingConfig":{"thinkingBudget":0}}""")]
    [InlineData(GeminiConfig.DefaultCleanupModel, """{"thinkingConfig":{"thinkingLevel":"low"}}""")]
    public void Cleanup_thinking_config_follows_the_model_generation(string model, string generationConfig)
    {
        var body = JsonNode.Parse(GeminiClient.BuildCleanupBody("PROMPT", model));

        var expected = JsonNode.Parse($$$"""
            {"contents":[{"role":"user","parts":[{"text":"PROMPT"}]}],
             "generationConfig":{{{generationConfig}}}}
            """);
        Assert.True(JsonNode.DeepEquals(expected, body), body?.ToJsonString());
    }

    // MARK: Transport

    [Fact]
    public async Task Key_travels_in_a_header_never_the_query_string()
    {
        _handler.Respond(HttpStatusCode.OK, Completed);

        var heard = await Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "gemini-transcribe-1", Endpoint, TranscriptionMode.Smart, [], [], TimeSpan.FromSeconds(30), CancellationToken.None);

        var request = Assert.Single(_handler.Requests);
        Assert.Equal(new EngineTranscript("Hello."), heard);
        Assert.Equal(new Uri("https://generativelanguage.googleapis.com/v1beta/interactions"), request.Uri);
        Assert.Equal("secret-key", request.Headers["x-goog-api-key"]);
        Assert.DoesNotContain("key=", request.Uri.Query, StringComparison.Ordinal);
        Assert.Equal("application/json", request.ContentType);
    }

    [Fact]
    public async Task A_resumable_decode_is_asked_for_the_rest_and_the_parts_are_joined()
    {
        _handler
            .Respond(HttpStatusCode.OK, """{"status":"requires_continuation","continuation_token":"tok-1","steps":[{"type":"model_output","content":[{"type":"text","text":"part one "}]}]}""")
            .Respond(HttpStatusCode.OK, """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"and the rest"}]}]}""");

        var heard = await Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], [], TimeSpan.FromSeconds(30), CancellationToken.None);

        Assert.Equal(new EngineTranscript("part one and the rest"), heard);
        Assert.Equal(2, _handler.Requests.Count);
        // The token is a top-level request field, and the audio is sent again with
        // it: the token resumes a decode OF that audio.
        var resumed = JsonNode.Parse(_handler.Requests[1].BodyText)?.AsObject();
        Assert.NotNull(resumed);
        Assert.Equal("tok-1", (string?)resumed["continuation_token"]);
        Assert.True(resumed.ContainsKey("input"));
        Assert.False((bool?)resumed["store"]);
        // A first request never carries one, so those bodies stay as pinned.
        Assert.False(JsonNode.Parse(_handler.Requests[0].BodyText)?.AsObject().ContainsKey("continuation_token"));
    }

    [Fact]
    public async Task An_unusable_continuation_keeps_the_part_that_already_arrived()
    {
        _handler
            .Respond(HttpStatusCode.OK, """{"status":"requires_continuation","continuation_token":"tok-1","steps":[{"type":"model_output","content":[{"type":"text","text":"the first half"}]}]}""")
            .Respond(HttpStatusCode.OK, """{"status":"failed","errors":[{"code":"invalid_request","message":"Bad continuation."}]}""");

        var heard = await Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], [], TimeSpan.FromSeconds(30), CancellationToken.None);

        Assert.Equal(new EngineTranscript("the first half", IsPartial: true), heard);
    }

    [Theory]
    [InlineData(200, """{"status":"failed","errors":[null,{"code":"api_error"},{"code":"https://example.test/payment_required","message":"SENTINEL"}]}""", "account_action")]
    [InlineData(200, """{"status":"failed","errors":[{"code":"quota_exceeded"},{"code":"authentication"},{"code":"payment_required"}]}""", "auth")]
    [InlineData(200, """{"status":"error","errors":[{"code":"api_error"}],"error":{"details":[{"reason":"API_KEY_SERVICE_BLOCKED"}]}}""", "auth")]
    [InlineData(200, """{"status":"failed","errors":[{"code":"permission_denied","message":"API_KEY_INVALID SENTINEL"}]}""", "auth")]
    [InlineData(200, """{"status":"failed","errors":[{"code":"api_error"},{"code":"quota_exceeded","message":"SENTINEL API key"}]}""", "quota")]
    [InlineData(200, """{"status":"failed","errors":[{"code":"invalid_request","message":"SENTINEL API key"}]}""", "bad_request")]
    [InlineData(200, """{"status":"failed","errors":[{"code":"model_not_found","message":"SENTINEL API key"}]}""", "model")]
    [InlineData(200, """{"status":"failed","errors":[{"code":"https://SENTINEL/api_error"}]}""", "network")]
    [InlineData(200, """{"status":"SENTINEL"}""", "network")]
    [InlineData(200, """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"first"},{"type":"text","text":"\uD800"}]}]}""", "network")]
    [InlineData(400, """{"error":{"code":"invalid_request","message":"SENTINEL for this API key"}}""", "bad_request")]
    [InlineData(400, """{"error":{"code":"failed_precondition","message":"SENTINEL API key"}}""", "account_action")]
    [InlineData(402, """{"error":{"message":"SENTINEL API key"}}""", "account_action")]
    [InlineData(403, """{"error":{"details":[{"reason":"FREE_TIER_VERIFICATION_REQUIRED"}]}}""", "account_action")]
    [InlineData(403, """{"error":{"code":"permission_denied","message":"Project has been denied access SENTINEL"}}""", "account_action")]
    [InlineData(404, """{"error":{"code":"model_not_found","message":"SENTINEL billing API key"}}""", "model")]
    [InlineData(429, """{"error":{"code":"too_many_requests","message":"SENTINEL API key"}}""", "rate_limit")]
    public async Task Request_errors_use_the_strongest_fault_and_keep_provider_echoes_private(int status, string body, string expected)
    {
        _handler.Respond((HttpStatusCode)status, body);
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], [], TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken));

        var mapped = FailureMapping.From(error);
        Assert.Equal(expected, mapped.ErrorCode);
        Assert.DoesNotContain("SENTINEL", $"{error.Detail} {error} {mapped.Detail}", StringComparison.Ordinal);
        Assert.Single(_handler.Requests);
    }

    [Fact]
    public async Task Malformed_unicode_on_a_continuation_keeps_only_validated_words()
    {
        _handler
            .Respond(HttpStatusCode.OK, """{"status":"incomplete","continuation_token":"t","steps":[{"type":"model_output","content":[{"type":"text","text":"first"}]}]}""")
            .Respond(HttpStatusCode.OK, """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"second"},{"type":"text","text":"\uDC00"}]}]}""");

        var heard = await Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], [], TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken);

        Assert.Equal(new EngineTranscript("first", IsPartial: true), heard);
        Assert.Equal(2, _handler.Requests.Count);
    }

    [Fact]
    public async Task Cleanup_only_joins_visible_text_on_a_natural_stop()
    {
        _handler.Respond(HttpStatusCode.OK, """
            {"candidates":[{"finishReason":"STOP","content":{"parts":[
                {"thought":true,"text":"hidden"},{"text":"Hello "},{"thought":false,"text":"there."}
            ]}}]}
            """);
        var text = await Client().CleanupAsync("p", GeminiConfig.DefaultCleanupModel, Endpoint,
            GeminiCleanupPass.Deadline, TestContext.Current.CancellationToken);
        Assert.Equal("Hello there.", text);
    }

    [Fact]
    public async Task A_server_that_always_wants_continuing_is_capped()
    {
        for (var i = 0; i < 10; i++)
        {
            _handler.Respond(HttpStatusCode.OK, """{"status":"requires_continuation","continuation_token":"t","steps":[{"type":"model_output","content":[{"type":"text","text":"x"}]}]}""");
        }

        var heard = await Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], [], TimeSpan.FromSeconds(30), CancellationToken.None);

        Assert.Equal(new EngineTranscript("x x x x x", IsPartial: true), heard);
        Assert.Equal(5, _handler.Requests.Count);
    }

    [Fact]
    public async Task A_resumed_decode_that_never_answers_keeps_the_part_that_already_arrived()
    {
        _handler
            .Respond(HttpStatusCode.OK, """{"status":"requires_continuation","continuation_token":"tok-1","steps":[{"type":"model_output","content":[{"type":"text","text":"the first half"}]}]}""")
            .Hang();

        var heard = await Clock.DriveAsync(
            Client().TranscribeInteractionAsync(FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], [], TimeSpan.FromSeconds(30), CancellationToken.None),
            _time);

        Assert.Equal(new EngineTranscript("the first half", IsPartial: true), heard);
    }

    [Fact]
    public async Task An_endpoint_override_keeps_its_path_prefix()
    {
        _handler.Respond(HttpStatusCode.OK, """{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"ok"}]}}]}""");

        await Client().CleanupAsync("p", "gemini-3.5-flash-lite", new Uri("https://proxy.example.com/gemini/"), TimeSpan.FromSeconds(2), CancellationToken.None);

        Assert.Equal(
            new Uri("https://proxy.example.com/gemini/v1beta/models/gemini-3.5-flash-lite:generateContent"),
            Assert.Single(_handler.Requests).Uri);
    }

    [Fact]
    public async Task A_short_retry_delay_on_429_is_honoured_once()
    {
        _handler
            .Respond(HttpStatusCode.TooManyRequests, """{"error":{"details":[{"retryDelay":"2s"}]}}""")
            .Respond(HttpStatusCode.OK, Completed);

        var text = await Clock.DriveAsync(
            Client().TranscribeInteractionAsync(FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], [], TimeSpan.FromSeconds(30), CancellationToken.None),
            _time);

        Assert.Equal("Hello.", text.Text);
        Assert.Equal(2, _handler.Requests.Count);
    }

    [Fact]
    public async Task A_second_429_or_a_long_delay_is_reported_not_waited_out()
    {
        _handler
            .Respond(HttpStatusCode.TooManyRequests, """{"error":{"details":[{"retryDelay":"1s"}]}}""")
            .Respond(HttpStatusCode.TooManyRequests, """{"error":{"details":[{"retryDelay":"1s"}]}}""")
            .Respond(HttpStatusCode.TooManyRequests, """{"error":{"details":[{"retryDelay":"30s"}]}}""");
        var client = Client();

        var twice = await Assert.ThrowsAsync<TranscriptionException>(() => Clock.DriveAsync(
            client.CleanupAsync("p", "m", Endpoint, TimeSpan.FromSeconds(5), CancellationToken.None), _time));
        var tooLong = await Assert.ThrowsAsync<TranscriptionException>(() =>
            client.CleanupAsync("p", "m", Endpoint, TimeSpan.FromSeconds(5), CancellationToken.None));

        Assert.Equal(TranscriptionErrorKind.RateLimitedTransient, twice.Kind);
        Assert.Equal(TranscriptionErrorKind.RateLimitedTransient, tooLong.Kind);
        Assert.Equal(3, _handler.Requests.Count);
    }

    [Fact]
    public async Task The_deadline_is_wall_clock_and_maps_to_timeout()
    {
        _handler.Hang();

        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Clock.DriveAsync(
            Client().CleanupAsync("p", "m", Endpoint, TimeSpan.FromSeconds(1.5), CancellationToken.None), _time));

        Assert.Equal(TranscriptionErrorKind.Timeout, error.Kind);
    }

    [Fact]
    public async Task Caller_cancellation_is_not_a_timeout()
    {
        _handler.Hang();
        using var cancel = new CancellationTokenSource();
        var call = Client().CleanupAsync("p", "m", Endpoint, TimeSpan.FromSeconds(30), cancel.Token);

        await cancel.CancelAsync();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => call);
    }

    [Theory]
    [InlineData(HttpRequestError.ConnectionError, SocketError.NetworkUnreachable, TranscriptionErrorKind.Offline)]
    [InlineData(HttpRequestError.ConnectionError, SocketError.ConnectionRefused, TranscriptionErrorKind.Network)]
    [InlineData(HttpRequestError.ResponseEnded, null, TranscriptionErrorKind.Network)]
    public async Task Transport_failures_map_to_offline_only_when_there_is_no_path(
        HttpRequestError error, SocketError? socket, TranscriptionErrorKind expected)
    {
        Exception? inner = socket is SocketError code ? new SocketException((int)code) : null;
        _handler.Throw(new HttpRequestException(error, "boom", inner));

        var thrown = await Assert.ThrowsAsync<TranscriptionException>(() =>
            Client().CleanupAsync("p", "m", Endpoint, TimeSpan.FromSeconds(5), CancellationToken.None));

        Assert.Equal(expected, thrown.Kind);
    }

    [Theory]
    // A host that does not resolve while Windows reports a connection is a typo
    // in the resource name or the endpoint override, not an outage: "offline"
    // would park the dictation until the next reconnect or launch.
    [InlineData(NetworkStatus.Online, TranscriptionErrorKind.Network)]
    [InlineData(NetworkStatus.Unknown, TranscriptionErrorKind.Network)]
    [InlineData(NetworkStatus.Offline, TranscriptionErrorKind.Offline)]
    public async Task A_name_that_does_not_resolve_is_offline_only_when_the_os_says_so(
        NetworkStatus status, TranscriptionErrorKind expected)
    {
        _network.Set(status);
        _handler.Throw(new HttpRequestException(HttpRequestError.NameResolutionError, "no such host", new SocketException((int)SocketError.HostNotFound)));

        var thrown = await Assert.ThrowsAsync<TranscriptionException>(() =>
            Client().CleanupAsync("p", "m", Endpoint, TimeSpan.FromSeconds(5), CancellationToken.None));

        Assert.Equal(expected, thrown.Kind);
    }

    // MARK: Key checks

    [Theory]
    [InlineData(HttpStatusCode.OK, "valid")]
    [InlineData(HttpStatusCode.BadRequest, "rejected")]
    [InlineData(HttpStatusCode.Forbidden, "rejected")]
    [InlineData(HttpStatusCode.ServiceUnavailable, "unreachable")]
    public async Task Key_check_tells_rejected_from_unreachable(HttpStatusCode status, string expected)
    {
        _handler.Respond(status, status == HttpStatusCode.OK
            ? """{"models":[{"name":"models/example"}]}""" : """[{"error":{"message":"API key not valid."}}]""");

        var check = await Client().ValidateKeyAsync(Endpoint, CancellationToken.None);

        Assert.Equal(expected, check switch
        {
            KeyCheck.Valid => "valid",
            KeyCheck.Rejected => "rejected",
            _ => "unreachable",
        });
        Assert.Equal(new Uri("https://generativelanguage.googleapis.com/v1beta/models?pageSize=1"), _handler.Requests[0].Uri);
    }

    [Theory]
    [InlineData(HttpStatusCode.BadRequest, "HTTP 400")]
    [InlineData(HttpStatusCode.Unauthorized, "minute")]
    [InlineData(HttpStatusCode.Forbidden, "HTTP 403")]
    public async Task A_rejected_key_only_carries_local_guidance(HttpStatusCode status, string guidance)
    {
        _handler.Respond(status, """[{"error":{"message":"SENTINEL"}}]""");

        var check = await Client().ValidateKeyAsync(Endpoint, TestContext.Current.CancellationToken);

        var refusal = Assert.IsType<KeyCheck.Rejected>(check);
        Assert.Contains(guidance, refusal.Message, StringComparison.Ordinal);
        Assert.DoesNotContain("SENTINEL", refusal.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("  ")]
    public async Task Empty_keys_are_rejected_before_validation(string? key)
    {
        Assert.IsType<KeyCheck.Rejected>(await Client(key).ValidateKeyAsync(Endpoint, TestContext.Current.CancellationToken));
        Assert.Empty(_handler.Requests);
    }

    [Theory]
    [InlineData("""{"models":[]}""")]
    [InlineData("""{"models":[{"name":"example"}]}""")]
    [InlineData("""{"models":[{"name":"models/"}]}""")]
    [InlineData("""{"models":[{"name":"models/a"},null]}""")]
    [InlineData("""{"models":[{"name":"models/\uD800"}]}""")]
    [InlineData("""{"models":[{"name":"models/a"}],"error":{"message":"SENTINEL"}}""")]
    public async Task An_unrecognizable_listing_cannot_validate_a_key(string body)
    {
        _handler.Respond(HttpStatusCode.OK, body);
        Assert.IsType<KeyCheck.Unreachable>(await Client().ValidateKeyAsync(Endpoint, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task No_answer_at_all_is_unreachable()
    {
        _handler.Throw(new HttpRequestException(HttpRequestError.NameResolutionError));

        Assert.IsType<KeyCheck.Unreachable>(await Client().ValidateKeyAsync(Endpoint, CancellationToken.None));
    }
}
