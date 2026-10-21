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

using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using WhisperJot.Core.Session;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>The transcription vectors the macOS suite generates, replayed against the port.</summary>
public sealed class TranscriptionVectorTests
{
    private sealed record TimeoutVector(
        double LiveFinal, double Connect, double TimeToFirstByte, double InterChunkStall, double SlowStateUI,
        IReadOnlyList<DeadlineCase> OverallDeadline);

    private sealed record DeadlineCase(double AudioSeconds, double DeadlineSeconds);

    private sealed record FailureVector(IReadOnlyList<FailureCase> Cases);

    private sealed record FailureCase(ErrorVector Error, string State, string? ErrorCode, string? ErrorMessage);

    private sealed record GeminiErrorsVector(
        IReadOnlyList<HttpCase> HttpErrors,
        IReadOnlyList<StatusCase> InteractionStatuses,
        IReadOnlyList<ParseVector> ExtractText,
        IReadOnlyList<ParseVector> ExtractInteractionText,
        IReadOnlyList<MessageCase> ErrorMessage,
        IReadOnlyList<DelayCase> RetryDelay);

    private sealed record HttpCase(int Status, string Body, bool ModelIsInPath, string ModelLabel, ErrorVector Error);

    private sealed record StatusCase(string Status, string Body, ErrorVector Error);

    private sealed record MessageCase(string Body, string? Message);

    private sealed record DelayCase(string Body, string? RetryAfter, double? Seconds);

    private sealed record ConfigVector(IReadOnlyList<ConfigCase> Cases);

    private sealed record ConfigCase(string Mode, IReadOnlyList<string> Vocabulary, WireConfig? Config);

    private sealed record WireConfig(
        string? Mode,
        [property: JsonPropertyName("custom_vocabulary")] IReadOnlyList<string>? CustomVocabulary);

    private sealed record OpenAIVector(
        string DefaultModel, IReadOnlyList<FieldsCase> FormFields, IReadOnlyList<OpenAIHttpCase> HttpErrors, IReadOnlyList<ParseVector> ExtractText);

    private sealed record FieldsCase(IReadOnlyList<string> Keywords, IReadOnlyList<FormField> Fields);

    private sealed record FormField(string Name, string Value);

    private sealed record OpenAIHttpCase(int Status, string Body, ErrorVector Error);

    private static byte[] Utf8(string text) => Encoding.UTF8.GetBytes(text);

    [Fact]
    public void Timeout_policy_matches()
    {
        var v = SharedVectors.Load<TimeoutVector>("timeout-policy.json");

        Assert.Equal(TimeSpan.FromSeconds(v.LiveFinal), TimeoutPolicy.LiveFinal);
        Assert.Equal(TimeSpan.FromSeconds(v.Connect), TimeoutPolicy.Connect);
        Assert.Equal(TimeSpan.FromSeconds(v.TimeToFirstByte), TimeoutPolicy.TimeToFirstByte);
        Assert.Equal(TimeSpan.FromSeconds(v.InterChunkStall), TimeoutPolicy.InterChunkStall);
        Assert.Equal(TimeSpan.FromSeconds(v.SlowStateUI), TimeoutPolicy.SlowStateUI);
        Assert.All(v.OverallDeadline, c =>
            Assert.Equal(c.DeadlineSeconds, TimeoutPolicy.OverallDeadline(TimeSpan.FromSeconds(c.AudioSeconds)).TotalSeconds, 6));
    }

    [Fact]
    public void Failure_mapping_matches_what_the_macOS_coordinator_writes()
    {
        var v = SharedVectors.Load<FailureVector>("failure-mapping.json");
        Assert.Equal(Enum.GetValues<TranscriptionErrorKind>().Length, v.Cases.Select(c => c.Error.Kind).Distinct().Count());

        foreach (var c in v.Cases)
        {
            var error = new TranscriptionException(c.Error.ParsedKind, c.Error.Detail, c.Error.Model);
            var mapping = FailureMapping.From(error);
            Assert.Equal(c.ErrorCode, mapping.ErrorCode);
            Assert.Equal(c.ErrorMessage, mapping.Detail);
            if (c.Error.ParsedKind == TranscriptionErrorKind.Offline)
            {
                // Offline is not a failure: the coordinator queues it (F1).
                Assert.Equal("done:queuedForRetry", c.State);
            }
            else
            {
                Assert.Equal($"failed:{mapping.Failure}", c.State, ignoreCase: true);
            }
        }
    }

    [Fact]
    public void Unknown_exceptions_map_to_a_retryable_network_failure()
    {
        Assert.Equal(new FailureMapping(DictationFailure.Network, "unknown", null), FailureMapping.From(new IOException("disk")));
    }

    [Fact]
    public void Gemini_http_errors_match()
    {
        var v = SharedVectors.Load<GeminiErrorsVector>("gemini-errors.json");
        Assert.All(v.HttpErrors, c => c.Error.AssertMatches(
            GeminiResponses.HttpError(c.Status, Utf8(c.Body), c.ModelLabel, c.ModelIsInPath), $"{c.Status} {c.Body}"));
    }

    [Fact]
    public void Gemini_interaction_statuses_match()
    {
        var v = SharedVectors.Load<GeminiErrorsVector>("gemini-errors.json");
        foreach (var c in v.InteractionStatuses)
        {
            using var document = JsonDocument.Parse(c.Body);
            c.Error.AssertMatches(GeminiResponses.MapInteractionStatus(c.Status, document.RootElement), $"{c.Status} {c.Body}");
        }
    }

    [Fact]
    public void Gemini_response_parsing_matches()
    {
        var v = SharedVectors.Load<GeminiErrorsVector>("gemini-errors.json");
        Assert.All(v.ExtractText, c => c.AssertParses(body => GeminiResponses.ExtractText(body)));
        Assert.All(v.ExtractInteractionText, c => c.AssertParses(body => GeminiResponses.ExtractInteractionText(body)));
        Assert.All(v.ErrorMessage, c => Assert.Equal(c.Message, GeminiResponses.ErrorMessage(Utf8(c.Body))));
    }

    [Fact]
    public void Gemini_retry_delay_matches()
    {
        var v = SharedVectors.Load<GeminiErrorsVector>("gemini-errors.json");
        Assert.All(v.RetryDelay, c =>
        {
            double? header = c.RetryAfter is null ? null : RetryConditionHeaderValue.Parse(c.RetryAfter).Delta?.TotalSeconds;
            Assert.Equal(c.Seconds, GeminiResponses.RetryDelaySeconds(Utf8(c.Body), header));
        });
    }

    [Fact]
    public void Gemini_transcription_config_matches_and_never_names_a_language()
    {
        var v = SharedVectors.Load<ConfigVector>("gemini-transcription-config.json");
        Assert.Equal(6, v.Cases.Count);
        foreach (var c in v.Cases)
        {
            var mode = Enum.Parse<TranscriptionMode>(c.Mode, ignoreCase: true);
            var config = GeminiClient.BuildTranscriptionConfig(mode, c.Vocabulary);
            Assert.Equal(c.Config?.Mode, config?.Mode);
            Assert.Equal(c.Config?.CustomVocabulary, config?.CustomVocabulary);

            var body = Encoding.UTF8.GetString(GeminiClient.BuildInteractionsBody(FakeEncoder.Upload, "m", mode, c.Vocabulary));
            Assert.DoesNotContain("language", body, StringComparison.OrdinalIgnoreCase);
        }
    }

    [Fact]
    public void OpenAI_fields_errors_and_parsing_match()
    {
        var v = SharedVectors.Load<OpenAIVector>("openai.json");

        Assert.Equal(OpenAIApi.DefaultModel, v.DefaultModel);
        Assert.All(v.FormFields, c => Assert.Equal(
            c.Fields.Select(f => (f.Name, f.Value)),
            OpenAIApi.FormFields(OpenAIApi.DefaultModel, c.Keywords)));
        Assert.All(v.HttpErrors, c => c.Error.AssertMatches(
            OpenAIApi.HttpError(c.Status, Utf8(c.Body), OpenAIApi.DefaultModel), $"{c.Status} {c.Body}"));
        Assert.All(v.ExtractText, c => c.AssertParses(body => OpenAIApi.ExtractText(body)));
    }
}
