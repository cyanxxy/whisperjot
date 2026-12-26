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
using WhisperJot.Core.Session;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class HintVerificationTests
{
    [Theory(Explicit = true)]
    [InlineData("fallback", 608)]
    [InlineData("locale", 15)]
    [InlineData("mode", 15)]
    [InlineData("media", 1)]
    [InlineData("quota", 1)]
    [InlineData("bound", 1)]
    public async Task Replay_hint_decisions_and_later_dictations(string group, int count)
    {
        string? path = Environment.GetEnvironmentVariable("JOT_HINT_CASES");
        Assert.NotNull(path);
        var token = TestContext.Current.CancellationToken;
        var violations = new List<string>();
        int seen = 0;
        await foreach (var line in File.ReadLinesAsync(path, token))
        {
            using var doc = JsonDocument.Parse(line);
            var item = doc.RootElement;
            if (item.GetProperty("group").GetString() == group)
            {
                await ReplayAsync(item, violations, token);
                seen++;
            }
        }
        Assert.Equal(count, seen);
        Assert.True(violations.Count == 0, $"{violations.Count} mismatches. {string.Join(" | ", violations.Take(3))}");
    }

    private static string[] Terms(JsonElement item, string key) =>
        [.. item.GetProperty(key).EnumerateArray().Select(value => value.GetString()!)];

    // Google AI Studio Transcribe, Interactions and API errors, checked
    // 2026-12-26. RecordingHandler accepts only the fixture exchanges.
    private static async Task ReplayAsync(JsonElement item, List<string> violations, CancellationToken cancellationToken)
    {
        var codes = Terms(item, "codes");
        var policy = new FakePolicySource();
        policy.Current = policy.Current with
        {
            Languages = new SpokenLanguages(codes),
            Mode = item.GetProperty("smart").GetBoolean() ? TranscriptionMode.Smart : TranscriptionMode.Verbatim,
        };
        var dictionary = new FakeDictionary();
        dictionary.Vocabulary.AddRange(Terms(item, "own"));
        var context = new DictationContext(ScreenTerms: Terms(item, "screen"));
        var clock = new FakeTimeProvider();
        using var handler = new RecordingHandler();
        using var http = new HttpClient(handler);
        var client = new GeminiClient(http, () => "fixture", clock);
        var service = new GeminiTranscriptionService(
            client, new GeminiCleanupPass(client, dictionary, policy, clock), policy, dictionary, new FakeEncoder(), clock);
        var rounds = item.GetProperty("rounds");
        int expected = rounds.GetArrayLength();
        foreach (var round in rounds.EnumerateArray())
        {
            handler.Respond((HttpStatusCode)round.GetProperty("status").GetInt32(), round.GetProperty("body").GetString()!);
        }
        bool refusal = item.GetProperty("group").GetString() is "media" or "quota" or "locale";
        if (refusal)
        {
            for (int i = 0; i < 6; i++)
            {
                handler.Respond((HttpStatusCode)rounds[0].GetProperty("status").GetInt32(), rounds[0].GetProperty("body").GetString()!);
            }
        }
        string outcome;
        try
        {
            var task = service.TranscribeAsync("fixture", TimeSpan.FromSeconds(1), context, cancellationToken);
            // The one scripted 503 pauses the service once. All HTTP
            // responses are immediate, including zero-delay 429 retries.
            clock.Advance(TranscriptionRetry.SilentRetryDelay);
            var heard = await task;
            Assert.Equal("heard", heard.RawTranscript);
            outcome = heard.IsPartial ? "partial" : "ok";
        }
        catch (TranscriptionException error)
        {
            outcome = error.Kind switch
            {
                TranscriptionErrorKind.Auth => "auth",
                TranscriptionErrorKind.BadRequest => "bad",
                TranscriptionErrorKind.RateLimitedDaily => "quota",
                _ => error.Kind.ToString(),
            };
        }
        Assert.Equal(item.GetProperty("result").GetString(), outcome);
        var requests = handler.Requests;
        string name = string.Join(",", codes);
        if (requests.Count != expected)
        {
            violations.Add($"{name} expected {expected} uploads, sent {requests.Count}");
        }
        for (int i = 0; i < requests.Count; i++)
        {
            using var body = JsonDocument.Parse(requests[i].Body);
            var root = body.RootElement;
            Assert.Equal("AQIDBA==", root.GetProperty("input")[0].GetProperty("data").GetString());
            string? actual = root.TryGetProperty("continuation_token", out var value) ? value.GetString() : "";
            if (i < expected)
            {
                Assert.Equal(rounds[i].GetProperty("token").GetString(), actual);
                CompareConfig(root, rounds[i].GetProperty("config"), name, violations);
            }
        }
        // The extra refusal responses must never be treated as probes.
        if (refusal)
        {
            if (item.GetProperty("group").GetString() == "locale" && requests.Count > 1)
            {
                Assert.True(requests[0].Body.AsSpan().SequenceEqual(requests[1].Body));
            }
            return;
        }
        int step = 0;
        foreach (var probe in item.GetProperty("follow").EnumerateArray())
        {
            if (step++ == 1)
            {
                dictionary.Vocabulary.Clear();
                dictionary.Vocabulary.Add("Edited");
            }
            handler.Respond(HttpStatusCode.OK, item.GetProperty("ok").GetString()!);
            await service.TranscribeAsync("fixture", TimeSpan.FromSeconds(1), new DictationContext(ScreenTerms: ["Later"]), cancellationToken);
            using var body = JsonDocument.Parse(handler.Requests[^1].Body);
            CompareConfig(body.RootElement, probe, name, violations);
        }
    }

    private static void CompareConfig(JsonElement root, JsonElement expected, string name, List<string> violations)
    {
        var actual = root.TryGetProperty("generation_config", out var generation)
            ? generation.GetProperty("transcription_config") : JsonElement.Parse("{}");
        if (!JsonElement.DeepEquals(expected, actual))
        {
            violations.Add($"{name} expected {expected}, sent {actual}");
        }
    }
}
