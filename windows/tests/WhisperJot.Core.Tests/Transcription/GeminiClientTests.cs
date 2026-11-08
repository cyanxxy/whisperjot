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
        var body = JsonNode.Parse(GeminiClient.BuildInteractionsBody(FakeEncoder.Upload, "gemini-3.5-transcribe", TranscriptionMode.Smart, ["Kubernetes"]));

        var expected = JsonNode.Parse("""
            {"model":"gemini-3.5-transcribe",
             "input":[{"type":"audio","mime_type":"audio/wav","data":"AQIDBA=="}],
             "generation_config":{"transcription_config":{"mode":"smart","custom_vocabulary":["Kubernetes"]}}}
            """);
        Assert.True(JsonNode.DeepEquals(expected, body), body?.ToJsonString());
    }

    [Fact]
    public void Verbatim_without_vocabulary_omits_the_generation_config()
    {
        var body = JsonNode.Parse(GeminiClient.BuildInteractionsBody(FakeEncoder.Upload, "m", TranscriptionMode.Verbatim, []))?.AsObject();

        Assert.NotNull(body);
        Assert.False(body.ContainsKey("generation_config"));
    }

    [Fact]
    public void Legacy_body_always_asks_for_word_timestamps()
    {
        var body = JsonNode.Parse(GeminiClient.BuildLegacyTranscribeBody(FakeEncoder.Upload, []));

        var expected = JsonNode.Parse("""
            {"contents":[{"role":"user","parts":[{"inline_data":{"mime_type":"audio/wav","data":"AQIDBA=="}}]}],
             "generationConfig":{"temperature":0,"audioTranscriptionConfig":{"wordTimestamp":true,"diarization":false}}}
            """);
        Assert.True(JsonNode.DeepEquals(expected, body), body?.ToJsonString());
    }

    [Theory]
    [InlineData("gemini-2.5-flash-lite", """{"thinkingBudget":0}""")]
    [InlineData("gemini-3.5-flash-lite", """{"thinkingLevel":"low"}""")]
    public void Cleanup_thinking_config_follows_the_model_generation(string model, string thinking)
    {
        var body = JsonNode.Parse(GeminiClient.BuildCleanupBody("PROMPT", model));

        var expected = JsonNode.Parse($$$"""
            {"contents":[{"role":"user","parts":[{"text":"PROMPT"}]}],
             "generationConfig":{"temperature":0,"thinkingConfig":{{{thinking}}}}}
            """);
        Assert.True(JsonNode.DeepEquals(expected, body), body?.ToJsonString());
    }

    // MARK: Transport

    [Fact]
    public async Task Key_travels_in_a_header_never_the_query_string()
    {
        _handler.Respond(HttpStatusCode.OK, Completed);

        var text = await Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "gemini-3.5-transcribe", Endpoint, TranscriptionMode.Smart, [], TimeSpan.FromSeconds(30), CancellationToken.None);

        var request = Assert.Single(_handler.Requests);
        Assert.Equal("Hello.", text);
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

        var text = await Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], TimeSpan.FromSeconds(30), CancellationToken.None);

        Assert.Equal("part one and the rest", text);
        Assert.Equal(2, _handler.Requests.Count);
        // The token is a top-level request field, and the audio is sent again with
        // it: the token resumes a decode OF that audio.
        var resumed = JsonNode.Parse(_handler.Requests[1].BodyText)?.AsObject();
        Assert.NotNull(resumed);
        Assert.Equal("tok-1", (string?)resumed["continuation_token"]);
        Assert.True(resumed.ContainsKey("input"));
        // A first request never carries one, so those bodies stay as pinned.
        Assert.False(JsonNode.Parse(_handler.Requests[0].BodyText)?.AsObject().ContainsKey("continuation_token"));
    }

    [Fact]
    public async Task An_unusable_continuation_keeps_the_part_that_already_arrived()
    {
        _handler
            .Respond(HttpStatusCode.OK, """{"status":"requires_continuation","continuation_token":"tok-1","steps":[{"type":"model_output","content":[{"type":"text","text":"the first half"}]}]}""")
            .Respond(HttpStatusCode.OK, """{"status":"failed","errors":[{"code":"invalid_request","message":"Bad continuation."}]}""");

        var text = await Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], TimeSpan.FromSeconds(30), CancellationToken.None);

        Assert.Equal("the first half", text);
    }

    [Fact]
    public async Task A_server_that_always_wants_continuing_is_capped()
    {
        for (var i = 0; i < 10; i++)
        {
            _handler.Respond(HttpStatusCode.OK, """{"status":"requires_continuation","continuation_token":"t","steps":[{"type":"model_output","content":[{"type":"text","text":"x"}]}]}""");
        }

        var text = await Client().TranscribeInteractionAsync(
            FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], TimeSpan.FromSeconds(30), CancellationToken.None);

        Assert.Equal("xxxxx", text);
        Assert.Equal(5, _handler.Requests.Count);
    }

    [Fact]
    public async Task An_endpoint_override_keeps_its_path_prefix()
    {
        _handler.Respond(HttpStatusCode.OK, """{"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}""");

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
            Client().TranscribeInteractionAsync(FakeEncoder.Upload, "m", Endpoint, TranscriptionMode.Smart, [], TimeSpan.FromSeconds(30), CancellationToken.None),
            _time);

        Assert.Equal("Hello.", text);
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
        _handler.Respond(status, """[{"error":{"message":"API key not valid."}}]""");

        var check = await Client().ValidateKeyAsync(Endpoint, CancellationToken.None);

        Assert.Equal(expected, check switch
        {
            KeyCheck.Valid => "valid",
            KeyCheck.Rejected => "rejected",
            _ => "unreachable",
        });
        Assert.Equal(new Uri("https://generativelanguage.googleapis.com/v1beta/models?pageSize=1"), _handler.Requests[0].Uri);
    }

    [Fact]
    public async Task A_rejected_key_carries_the_server_message()
    {
        _handler.Respond(HttpStatusCode.BadRequest, """[{"error":{"message":"API key not valid."}}]""");

        var check = await Client().ValidateKeyAsync(Endpoint, CancellationToken.None);

        Assert.Equal(new KeyCheck.Rejected("API key not valid."), check);
    }

    [Fact]
    public async Task No_answer_at_all_is_unreachable()
    {
        _handler.Throw(new HttpRequestException(HttpRequestError.NameResolutionError));

        Assert.IsType<KeyCheck.Unreachable>(await Client().ValidateKeyAsync(Endpoint, CancellationToken.None));
    }

    [Fact]
    public async Task Resolve_returns_the_first_reachable_model()
    {
        _handler.Respond(HttpStatusCode.NotFound).Respond(HttpStatusCode.OK);

        var model = await Client().ResolveAvailableModelAsync(["gemini-x", "gemini-y", "gemini-z"], Endpoint, CancellationToken.None);

        Assert.Equal("gemini-y", model);
        Assert.Equal(2, _handler.Requests.Count);
    }
}
