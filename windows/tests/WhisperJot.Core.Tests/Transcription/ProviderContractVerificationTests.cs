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
using System.Text;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

// Contracts in docs/design/transcription. Google Interactions and
// generateContent, OpenRouter GET /key and STT references checked 2026-12-30.
public sealed class ProviderContractVerificationTests
{
    [Fact]
    public void Missing_text_is_not_silence()
    {
        Assert.Empty(GeminiResponses.ParseInteraction(
            """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":""}]}]}"""u8).Text);
        var error = Assert.Throws<TranscriptionException>(() => GeminiResponses.ParseInteraction(
            """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text"}]}]}"""u8));
        Assert.Equal(TranscriptionErrorKind.Network, error.Kind);
    }

    [Fact]
    public void A_malformed_second_part_cannot_complete_a_transcript()
    {
        var error = Assert.Throws<TranscriptionException>(() => GeminiResponses.ParseInteraction(
            """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"first"},{"type":"text","text":42}]}]}"""u8));
        Assert.Equal(TranscriptionErrorKind.Network, error.Kind);
    }

    [Theory]
    [InlineData("quota_exceeded", TranscriptionErrorKind.RateLimitedDaily)]
    [InlineData("rate_limit_exceeded", TranscriptionErrorKind.RateLimitedTransient)]
    [InlineData("too_many_requests", TranscriptionErrorKind.RateLimitedTransient)]
    public void Rate_limit_code_outranks_key_wording(string code, TranscriptionErrorKind expected)
    {
        var body = Encoding.UTF8.GetBytes($$$"""{"error":{"code":"{{{code}}}","message":"Limit for this API key"}}""");
        Assert.Equal(expected, GeminiResponses.HttpError(429, body, "test", false).Kind);
    }

    [Theory]
    [InlineData("""{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"Please bring the green notebook"}]}}""",
                "Please bring the green notebook today.")]
    [InlineData("""{"finishReason":"STOP","content":{"parts":[{"thought":true,"text":"First "},{"text":"Please bring the green notebook today!"}]}}""",
                "Please bring the green notebook today!")]
    public async Task Cleanup_only_uses_complete_visible_text(string candidate, string expected)
    {
        const string Raw = "Please bring the green notebook today.";
        using var handler = new RecordingHandler().Respond(HttpStatusCode.OK, """{"candidates":[""" + candidate + "]}");
        using var http = new HttpClient(handler);
        var policy = new FakePolicySource();
        var clock = new FakeTimeProvider();
        var pass = new GeminiCleanupPass(new GeminiClient(http, () => "fixture", clock), new FakeDictionary(), policy, clock);
        var text = await pass.CleanupOrFallbackAsync(Raw, new DictationContext(), policy.Current.Gemini,
            TestContext.Current.CancellationToken);
        Assert.Single(handler.Requests);
        Assert.Equal(expected, text);
    }

    [Fact]
    public async Task Missing_Google_key_stops_before_uploading()
    {
        using var handler = new RecordingHandler().Respond(HttpStatusCode.Unauthorized, "{}");
        using var http = new HttpClient(handler);
        var client = new GeminiClient(http, () => null, new FakeTimeProvider());
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => client.TranscribeInteractionAsync(
            FakeEncoder.Upload, "fixture", GeminiConfig.DefaultEndpoint, TranscriptionMode.Verbatim,
            [], [], TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken));
        Assert.Equal(TranscriptionErrorKind.Auth, error.Kind);
        Assert.Empty(handler.Requests);
    }

    [Theory]
    [InlineData("""{"models":[{"name":"models/example"}]}""", true)]
    [InlineData("<html>", false)]
    public async Task Google_key_check_needs_a_model_list(string body, bool valid)
    {
        using var handler = new RecordingHandler().Respond(HttpStatusCode.OK, body);
        using var http = new HttpClient(handler);
        var client = new GeminiClient(http, () => "fixture", new FakeTimeProvider());
        var result = await client.ValidateKeyAsync(GeminiConfig.DefaultEndpoint, TestContext.Current.CancellationToken);
        Assert.Single(handler.Requests);
        Assert.Equal<KeyCheck>(valid ? new KeyCheck.Valid() : new KeyCheck.Unreachable(), result);
    }

    [Theory]
    [InlineData("""{"data":{"is_management_key":false}}""", "valid")]
    [InlineData("""{"data":{"is_management_key":true}}""", "rejected")]
    [InlineData("""{"data":{"is_provisioning_key":true}}""", "rejected")]
    [InlineData("""{"error":{"code":401}}""", "unverified")]
    [InlineData("<html>", "unverified")]
    public async Task OpenRouter_checks_key_role(string body, string expected)
    {
        using var handler = new RecordingHandler().Respond(HttpStatusCode.OK, body);
        using var http = new HttpClient(handler);
        var engine = new OpenRouterEngine(http, () => "fixture", time: new FakeTimeProvider());
        var result = await engine.ValidateKeyAsync(TestContext.Current.CancellationToken);
        Assert.Single(handler.Requests);
        Assert.Equal(expected, result switch
        {
            KeyCheck.Valid => "valid",
            KeyCheck.Rejected => "rejected",
            KeyCheck.Unreachable => "unverified",
            _ => throw new InvalidOperationException(),
        });
    }

    [Fact]
    public void One_invalid_term_cannot_disable_later_hints()
    {
        static bool Refuses(string message) =>
            OpenRouterApi.RefusesKeyterms(new TranscriptionException(TranscriptionErrorKind.BadRequest, message));

        Assert.True(Refuses("The selected model does not support keyterms."));
        Assert.False(Refuses("keyterms[0] is too long"));
    }

    [Theory]
    [InlineData(413)]
    [InlineData(415)]
    public async Task OpenRouter_media_refusal_stops_hint_retries(int status)
    {
        using var handler = new RecordingHandler();
        for (int i = 0; i < 8; i++)
        {
            handler.Respond((HttpStatusCode)status, "{}");
        }
        using var http = new HttpClient(handler);
        var clock = new FakeTimeProvider();
        var policy = new FakePolicySource();
        var dictionary = new FakeDictionary();
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "fixture", clock), dictionary, policy, clock);
        var engine = new OpenRouterEngine(http, () => "fixture", () => "openai/gpt-transcribe", clock,
            languages: () => new SpokenLanguages(["en"]));
        var service = new EngineTranscriptionService(engine, new FakeEncoder(), cleanup, policy, dictionary, () => false, clock);
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => service.TranscribeAsync(
            "fixture", TimeSpan.FromSeconds(1), new DictationContext(ScreenTerms: ["Kubernetes"]), TestContext.Current.CancellationToken));
        Assert.Equal(TranscriptionErrorKind.BadRequest, error.Kind);
        var first = handler.Requests[0].BodyText;
        Assert.Contains("keyterms[]", first, StringComparison.Ordinal);
        Assert.Contains("name=\"language\"", first, StringComparison.Ordinal);
        Assert.Single(handler.Requests);
    }

    [Fact]
    public void Applying_a_batch_only_model_is_rejected()
    {
        const string Model = "mistralai/voxtral-mini-transcribe-3-1";
        Assert.Null(TranscriptionProvider.OpenRouter.ModelOverrideProblem(Model));
        Assert.NotNull(TranscriptionProvider.OpenRouter.ModelOverrideProblem(Model + ":batch"));
    }

    [Theory]
    [InlineData("""{"data":[{"id":"openai/gpt-transcribe"},null]}""")]
    [InlineData("""{"data":[{"id":"openai/gpt-transcribe"},{"id":"openai/gpt-transcribe"}]}""")]
    public void Picker_keeps_one_valid_entry_per_model(string body)
    {
        Assert.Equal("openai/gpt-transcribe", Assert.Single(OpenRouterApi.Catalog(Encoding.UTF8.GetBytes(body))).Id);
    }

    [Fact]
    public void OpenRouter_error_cannot_become_complete_text()
    {
        Assert.Empty(OpenRouterApi.ExtractText("""{"text":""}"""u8));
        var error = Assert.Throws<TranscriptionException>(() => OpenRouterApi.ExtractText(
            """{"text":"first","error":{"code":502,"message":"provider failed"}}"""u8));
        Assert.Equal(TranscriptionErrorKind.Network, error.Kind);
    }
}
