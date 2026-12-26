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
using System.Text.Json;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class ContinuationVerificationTests
{
    private const string More = """{"status":"requires_continuation","continuation_token":"t","steps":[{"type":"model_output","content":[{"type":"text","text":"first"}]}]}""";
    private const string Done = """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"last"}]}]}""";

    private static Task<EngineTranscript> SendAsync(GeminiClient client, CancellationToken cancellationToken) =>
        client.TranscribeInteractionAsync(
            FakeEncoder.Upload, "fixture", GeminiConfig.DefaultEndpoint, TranscriptionMode.Smart,
            ["Spanner"], ["en"], TimeSpan.FromSeconds(32), cancellationToken);

    // Google AI Studio Interactions API, checked 2026-12-26. Compare the
    // actual JSON on each round, including every opaque continuation token.
    [Fact(Explicit = true)]
    public async Task Every_reply_script_through_the_client()
    {
        var token = TestContext.Current.CancellationToken;
        string? path = Environment.GetEnvironmentVariable("JOT_INTERACTION_CASES");
        Assert.NotNull(path);
        int count = 0;
        await foreach (var line in File.ReadLinesAsync(path, token))
        {
            using var doc = JsonDocument.Parse(line);
            var item = doc.RootElement;
            var name = item.GetProperty("name").GetString();
            var rounds = item.GetProperty("rounds");
            var verdict = item.GetProperty("verdict").GetString();
            using var handler = new RecordingHandler();
            foreach (var round in rounds.EnumerateArray())
            {
                handler.Respond((HttpStatusCode)round.GetProperty("status").GetInt32(), round.GetProperty("body").GetString()!);
            }
            using var http = new HttpClient(handler);
            try
            {
                var heard = await SendAsync(new GeminiClient(http, () => "fixture", new FakeTimeProvider()), token);
                Assert.Equal(item.GetProperty("text").GetString(), heard.Text);
                Assert.True(verdict == (heard.IsPartial ? "partial" : "complete"), name);
            }
            catch (TranscriptionException e)
            {
                Assert.True(verdict == "error", $"{name} threw {e.Kind}");
            }
            var requests = handler.Requests;
            Assert.Equal(rounds.GetArrayLength(), requests.Count);
            for (int i = 0; i < requests.Count; i++)
            {
                using var body = JsonDocument.Parse(requests[i].Body);
                Assert.True(JsonElement.DeepEquals(rounds[i].GetProperty("request"), body.RootElement), $"{name}, round {i}");
            }
            count++;
        }
        Assert.Equal(2179, count);
    }

    [Fact]
    public async Task Caller_cancellation_while_waiting_propagates_at_every_round()
    {
        for (int stop = 0; stop < 5; stop++)
        {
            using var source = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
            using var handler = new RecordingHandler();
            for (int i = 0; i < stop; i++)
            {
                handler.Respond(HttpStatusCode.OK, More);
            }
            handler.Hang();
            using var http = new HttpClient(handler);
            var task = SendAsync(new GeminiClient(http, () => "fixture", new FakeTimeProvider()), source.Token);
            int pending = handler.Requests.Count;
            await source.CancelAsync();
            try
            {
                await task;
                Assert.Fail("cancelled request returned a transcript");
            }
            catch (OperationCanceledException)
            {
                Assert.True(source.IsCancellationRequested);
            }
            Assert.Equal(stop + 1, pending);
            Assert.Equal(stop + 1, handler.Requests.Count);
        }
    }

    [Fact]
    public async Task Budget_controls_whether_another_round_can_start()
    {
        foreach (int milliseconds in new[] { 0, 29000, 29999, 30000, 30001, 31999 })
        {
            var clock = new FakeTimeProvider();
            using var handler = new RecordingHandler()
                .Respond(HttpStatusCode.OK, More, _ => clock.Advance(TimeSpan.FromMilliseconds(milliseconds)))
                .Respond(HttpStatusCode.OK, Done);
            using var http = new HttpClient(handler);
            var heard = await SendAsync(new GeminiClient(http, () => "fixture", clock), TestContext.Current.CancellationToken);
            Assert.Equal(milliseconds < 30000 ? new EngineTranscript("first last") : new EngineTranscript("first", true), heard);
            Assert.Equal(milliseconds < 30000 ? 2 : 1, handler.Requests.Count);
        }
    }

    [Fact(Explicit = true)]
    public async Task Rate_limit_wait_must_fit_the_remaining_decode_budget()
    {
        var clock = new FakeTimeProvider();
        using var handler = new RecordingHandler()
            .Respond(HttpStatusCode.OK, More, _ => clock.Advance(TimeSpan.FromSeconds(29)))
            .Respond(HttpStatusCode.TooManyRequests, """{"error":{"details":[{"retryDelay":"4s"}]}}""")
            .Respond(HttpStatusCode.OK, Done);
        using var http = new HttpClient(handler);
        var task = SendAsync(new GeminiClient(http, () => "fixture", clock), TestContext.Current.CancellationToken);
        int beforeWait = handler.Requests.Count;
        clock.Advance(TimeSpan.FromSeconds(4));
        var heard = await task;
        Assert.Equal(2, beforeWait);
        Assert.True(handler.Requests.Count == 2 && heard == new EngineTranscript("first", true),
            $"32s budget, 29s elapsed, 4s hint, {handler.Requests.Count} requests, result {heard}");
    }

    [Fact(Explicit = true)]
    public async Task Canonical_spellings_produce_equivalent_joins()
    {
        foreach (var tail in new[] { "é", "e\u0301" })
        {
            using var handler = new RecordingHandler()
                .Respond(HttpStatusCode.OK, More.Replace("first", "caf", StringComparison.Ordinal))
                .Respond(HttpStatusCode.OK, Done.Replace("last", tail, StringComparison.Ordinal));
            using var http = new HttpClient(handler);
            var heard = await SendAsync(new GeminiClient(http, () => "fixture", new FakeTimeProvider()), TestContext.Current.CancellationToken);
            Assert.Equal("café", heard.Text.Normalize());
        }
    }
}
