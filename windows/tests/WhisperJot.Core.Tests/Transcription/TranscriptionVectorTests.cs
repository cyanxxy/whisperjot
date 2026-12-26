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
using System.Text.Json.Nodes;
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
        IReadOnlyList<ResponseCase> InteractionResponses,
        IReadOnlyList<MessageCase> ErrorMessage,
        IReadOnlyList<DelayCase> RetryDelay);

    /// <summary>
    /// Text AND continuation token, so the two statuses that carry usable words —
    /// <c>incomplete</c> and <c>requires_continuation</c> — are pinned on both
    /// platforms rather than re-derived by hand.
    /// </summary>
    private sealed record ResponseCase(string Body, string? Text, string? ContinuationToken, ErrorVector? Error);

    private sealed record HttpCase(int Status, string Body, bool ModelIsInPath, string ModelLabel, ErrorVector Error);

    private sealed record StatusCase(string Status, string Body, ErrorVector Error);

    private sealed record MessageCase(string Body, string? Message);

    private sealed record DelayCase(string Body, string? RetryAfter, double? Seconds);

    private sealed record ConfigVector(IReadOnlyList<ConfigCase> Cases);

    private sealed record ConfigCase(string Mode, IReadOnlyList<string> Vocabulary, IReadOnlyList<string> Languages, WireConfig? Config);

    private sealed record WireConfig(
        string? Mode,
        [property: JsonPropertyName("custom_vocabulary")] IReadOnlyList<string>? CustomVocabulary,
        [property: JsonPropertyName("language_codes")] IReadOnlyList<string>? LanguageCodes);

    private sealed record OpenAIVector(
        string DefaultModel, int MaxKeywords, IReadOnlyList<FieldsCase> FormFields,
        IReadOnlyList<EngineHttpCase> HttpErrors, IReadOnlyList<ParseVector> ExtractText);

    private sealed record FieldsCase(IReadOnlyList<string> Keywords, IReadOnlyList<FormField> Fields);

    private sealed record OpenRouterVector(
        string DefaultModel, int MaxKeyterms, IReadOnlyList<FieldsCase> FormFields, IReadOnlyList<ModelNameCase> ModelNames,
        IReadOnlyList<EngineHttpCase> HttpErrors, IReadOnlyList<WaitCase> RetryAfterWaits, IReadOnlyList<RefusalCase> KeytermRefusals, IReadOnlyList<FormatCase> Formats,
        IReadOnlyList<CatalogCase> Catalog, IReadOnlyList<ParseVector> ExtractText);

    private sealed record WaitCase(int Status, string Body, bool Waits);

    private sealed record CatalogCase(string Body, IReadOnlyList<OpenRouterModel> Models);

    private sealed record ModelNameCase(string Name, string? Problem);

    private sealed record RefusalCase(ErrorVector Error, bool RefusesKeyterms, bool MaySurfaceKeyterms);

    private sealed record FormatCase(string Model, bool Wav);

    private sealed record FormField(string Name, string Value);

    private sealed record EngineHttpCase(int Status, string Body, ErrorVector Error);

    private sealed record EngineFieldsCase(IReadOnlyList<string> Keywords, bool Clean, IReadOnlyList<FormField> Fields);

    private sealed record MicrosoftVector(
        string DefaultModel,
        string ApiVersion,
        IReadOnlyList<string> BatchRegions,
        IReadOnlyList<ResourceCase> ResourceNames,
        string TranscribeURL,
        string LocalesURL,
        IReadOnlyList<DefinitionCase> Definitions,
        IReadOnlyList<EngineHttpCase> HttpErrors,
        IReadOnlyList<ParseVector> ExtractText);

    private sealed record ResourceCase(string Name, string? Problem);

    private sealed record DefinitionCase(IReadOnlyList<string> Keywords, bool Clean, string Definition);

    private sealed record FormEngineVector(
        string DefaultModel, int MaxKeyterms, IReadOnlyList<EngineFieldsCase> FormFields, IReadOnlyList<EngineHttpCase> HttpErrors,
        IReadOnlyList<ParseVector> ExtractText);

    private sealed record MetaVector(
        string DefaultModel, IReadOnlyList<MetaRequestCase> Requests, IReadOnlyList<EngineHttpCase> HttpErrors,
        IReadOnlyList<ParseVector> ExtractTranscript);

    private sealed record MetaRequestCase(string Model, IReadOnlyList<string> Keywords, string Request);

    private static byte[] Utf8(string text) => Encoding.UTF8.GetBytes(text);

    /// <summary>The same JSON, whatever the key order or string escaping.</summary>
    private static void AssertSameJson(string expected, string actual) =>
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(expected), JsonNode.Parse(actual)), $"expected {expected}, got {actual}");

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
            if (c.Error.ParsedKind == TranscriptionErrorKind.NoSpeech)
            {
                // Nobody spoke: a quiet end, and nothing written.
                Assert.Equal("done:silent", c.State);
                continue;
            }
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
            c.Error.AssertMatches(
                GeminiResponses.MapInteractionStatus(c.Status, document.RootElement, GeminiConfig.DefaultTranscribeModel),
                $"{c.Status} {c.Body}");
        }
    }

    [Fact]
    public void Gemini_interaction_responses_keep_partial_transcripts()
    {
        var v = SharedVectors.Load<GeminiErrorsVector>("gemini-errors.json");
        foreach (var c in v.InteractionResponses)
        {
            var body = Encoding.UTF8.GetBytes(c.Body);
            if (c.Error is { } expected)
            {
                expected.AssertMatches(
                    Assert.Throws<TranscriptionException>(
                        () => GeminiResponses.ParseInteraction(body, GeminiConfig.DefaultTranscribeModel)),
                    c.Body);
                continue;
            }
            var parsed = GeminiResponses.ParseInteraction(body, GeminiConfig.DefaultTranscribeModel);
            Assert.Equal(c.Text, parsed.Text);
            Assert.Equal(c.ContinuationToken, parsed.ContinuationToken);
        }
    }

    [Fact]
    public void Gemini_response_parsing_matches()
    {
        var v = SharedVectors.Load<GeminiErrorsVector>("gemini-errors.json");
        Assert.All(v.ExtractText, c => c.AssertParses(body => GeminiResponses.ExtractText(body)));
        Assert.All(v.ExtractInteractionText,
            c => c.AssertParses(body => GeminiResponses.ParseInteraction(body, GeminiConfig.DefaultTranscribeModel).Text));
        Assert.All(v.ErrorMessage, c => Assert.Equal(c.Message, GeminiResponses.ErrorMessage(Utf8(c.Body))));
    }

    [Fact]
    public void Gemini_retry_delay_matches()
    {
        var v = SharedVectors.Load<GeminiErrorsVector>("gemini-errors.json");
        Assert.All(v.RetryDelay, c =>
        {
            // TryParse, as the response headers do: a header .NET cannot read is no header at all.
            double? header = RetryConditionHeaderValue.TryParse(c.RetryAfter, out var parsed) ? parsed.Delta?.TotalSeconds : null;
            Assert.Equal(c.Seconds, GeminiResponses.RetryDelaySeconds(Utf8(c.Body), header));
        });
    }

    [Fact]
    public void Gemini_transcription_config_matches_and_smart_mode_never_names_a_language()
    {
        var v = SharedVectors.Load<ConfigVector>("gemini-transcription-config.json");
        Assert.Equal(10, v.Cases.Count);
        foreach (var c in v.Cases)
        {
            var mode = Enum.Parse<TranscriptionMode>(c.Mode, ignoreCase: true);
            var config = GeminiClient.BuildTranscriptionConfig(mode, c.Vocabulary, c.Languages);
            Assert.Equal(c.Config?.Mode, config?.Mode);
            Assert.Equal(c.Config?.CustomVocabulary, config?.CustomVocabulary);
            Assert.Equal(c.Config?.LanguageCodes, config?.LanguageCodes);

            var body = Encoding.UTF8.GetString(GeminiClient.BuildInteractionsBody(FakeEncoder.Upload, "m", mode, c.Vocabulary, c.Languages));
            // Naming one switches smart mode off without a word.
            Assert.Equal(mode == TranscriptionMode.Verbatim && c.Languages.Count > 0, body.Contains("language", StringComparison.OrdinalIgnoreCase));
        }
    }

    [Fact]
    public void OpenAI_fields_errors_and_parsing_match()
    {
        var v = SharedVectors.Load<OpenAIVector>("openai.json");

        Assert.Equal(OpenAIApi.DefaultModel, v.DefaultModel);
        Assert.Equal(OpenAIApi.MaxKeywords, v.MaxKeywords);
        Assert.All(v.FormFields, c => Assert.Equal(
            c.Fields.Select(f => (f.Name, f.Value)),
            OpenAIApi.FormFields(OpenAIApi.DefaultModel, c.Keywords)));
        Assert.All(v.HttpErrors, c => c.Error.AssertMatches(
            OpenAIApi.HttpError(c.Status, Utf8(c.Body), OpenAIApi.DefaultModel), $"{c.Status} {c.Body}"));
        Assert.All(v.ExtractText, c => c.AssertParses(body => OpenAIApi.ExtractText(body)));
    }

    [Fact]
    public void OpenRouter_fields_model_names_errors_and_parsing_match()
    {
        var v = SharedVectors.Load<OpenRouterVector>("openrouter.json");

        Assert.Equal(OpenRouterApi.DefaultModel, v.DefaultModel);
        Assert.Equal(OpenRouterApi.MaxKeyterms, v.MaxKeyterms);
        Assert.All(v.FormFields, c => Assert.Equal(
            c.Fields.Select(f => (f.Name, f.Value)),
            OpenRouterApi.FormFields(OpenRouterApi.DefaultModel, c.Keywords)));
        Assert.All(v.ModelNames, c => Assert.Equal(c.Problem, OpenRouterApi.ModelProblem(c.Name)));
        Assert.All(v.HttpErrors, c => c.Error.AssertMatches(
            OpenRouterApi.HttpError(c.Status, Utf8(c.Body), OpenRouterApi.DefaultModel), $"{c.Status} {c.Body}"));
        Assert.All(v.RetryAfterWaits, c => Assert.Equal(c.Waits, OpenRouterApi.WaitsForRetryAfter(c.Status, Utf8(c.Body))));
        Assert.All(v.KeytermRefusals, c =>
        {
            var error = new TranscriptionException(c.Error.ParsedKind, c.Error.Detail, c.Error.Model);
            Assert.Equal(c.RefusesKeyterms, OpenRouterApi.RefusesKeyterms(error));
            Assert.Equal(c.MaySurfaceKeyterms, OpenRouterApi.MaySurfaceKeyterms(error));
        });
        Assert.All(v.Formats, c => Assert.Equal(c.Wav, OpenRouterApi.SendsWav(c.Model)));
        Assert.All(v.Catalog, c => Assert.Equal(c.Models, OpenRouterApi.Catalog(Utf8(c.Body))));
        Assert.All(v.ExtractText, c => c.AssertParses(body => OpenRouterApi.ExtractText(body)));
    }

    [Fact]
    public void Microsoft_definition_errors_and_parsing_match()
    {
        var v = SharedVectors.Load<MicrosoftVector>("microsoft.json");

        Assert.Equal(MicrosoftApi.DefaultModel, v.DefaultModel);
        Assert.Equal(MicrosoftApi.ApiVersion, v.ApiVersion);
        Assert.Equal(v.BatchRegions, MicrosoftApi.BatchRegions);
        Assert.All(v.ResourceNames, c => Assert.Equal(c.Problem, MicrosoftApi.ResourceNameProblem(c.Name)));
        Assert.Equal(new Uri(v.TranscribeURL), MicrosoftApi.TranscribeUri("my-speech"));
        Assert.Equal(new Uri(v.LocalesURL), MicrosoftApi.LocalesUri("my-speech"));
        Assert.All(v.Definitions, c => AssertSameJson(c.Definition, MicrosoftApi.Definition(MicrosoftApi.DefaultModel, c.Keywords, c.Clean)));
        Assert.All(v.HttpErrors, c => c.Error.AssertMatches(
            MicrosoftApi.HttpError(c.Status, Utf8(c.Body), MicrosoftApi.DefaultModel), $"{c.Status} {c.Body}"));
        Assert.All(v.ExtractText, c => c.AssertParses(body => MicrosoftApi.ExtractText(body)));
    }

    [Fact]
    public void ElevenLabs_fields_errors_and_parsing_match()
    {
        var v = SharedVectors.Load<FormEngineVector>("elevenlabs.json");

        Assert.Equal(ElevenLabsApi.DefaultModel, v.DefaultModel);
        Assert.Equal(ElevenLabsApi.MaxKeyterms, v.MaxKeyterms);
        Assert.All(v.FormFields, c => Assert.Equal(
            c.Fields.Select(f => (f.Name, f.Value)),
            ElevenLabsApi.FormFields(ElevenLabsApi.DefaultModel, c.Keywords, c.Clean)));
        Assert.All(v.HttpErrors, c => c.Error.AssertMatches(
            ElevenLabsApi.HttpError(c.Status, Utf8(c.Body), ElevenLabsApi.DefaultModel), $"{c.Status} {c.Body}"));
        Assert.All(v.ExtractText, c => c.AssertParses(body => ElevenLabsApi.ExtractText(body)));
    }

    [Fact]
    public void Grok_fields_errors_and_parsing_match()
    {
        var v = SharedVectors.Load<FormEngineVector>("xai.json");

        Assert.Equal(GrokApi.DefaultModel, v.DefaultModel);
        Assert.Equal(GrokApi.MaxKeyterms, v.MaxKeyterms);
        Assert.All(v.FormFields, c => Assert.Equal(
            c.Fields.Select(f => (f.Name, f.Value)),
            GrokApi.FormFields(GrokApi.DefaultModel, c.Keywords, c.Clean)));
        Assert.All(v.HttpErrors, c => c.Error.AssertMatches(
            GrokApi.HttpError(c.Status, Utf8(c.Body), GrokApi.DefaultModel), $"{c.Status} {c.Body}"));
        Assert.All(v.ExtractText, c => c.AssertParses(body => GrokApi.ExtractText(body)));
    }

    [Fact]
    public void Meta_request_errors_and_parsing_match()
    {
        var v = SharedVectors.Load<MetaVector>("meta-muse.json");

        Assert.Equal(MetaApi.DefaultModel, v.DefaultModel);
        Assert.All(v.Requests, c => AssertSameJson(c.Request, MetaApi.RequestSettings(c.Model, c.Keywords)));
        Assert.All(v.HttpErrors, c => c.Error.AssertMatches(
            MetaApi.HttpError(c.Status, Utf8(c.Body), MetaApi.DefaultModel), $"{c.Status} {c.Body}"));
        Assert.All(v.ExtractTranscript, c => c.AssertParses(body => MetaApi.ExtractTranscript(body)));
    }
}
