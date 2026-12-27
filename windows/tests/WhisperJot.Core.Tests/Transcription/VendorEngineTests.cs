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

/// <summary>
/// What the Microsoft, ElevenLabs, xAI and Meta engines put on the wire, as
/// each vendor documents it; the pure parts are replayed from the macOS
/// vectors in <see cref="TranscriptionVectorTests"/>.
/// </summary>
public sealed class VendorEngineTests
{
    private static readonly AudioUpload Flac = new(new byte[] { 0x66, 0x4C, 0x61, 0x43 }, "audio/flac", "audio.flac");
    private static readonly AudioUpload Wav = new(new byte[] { 0x52, 0x49, 0x46, 0x46 }, "audio/wav", "audio.wav");
    private static readonly TimeSpan Deadline = TimeSpan.FromSeconds(30);

    private static CancellationToken Token => TestContext.Current.CancellationToken;

    private static string Describe(KeyCheck check) => check switch
    {
        KeyCheck.Valid => "valid",
        KeyCheck.Rejected rejected => rejected.Message ?? "rejected",
        _ => "unreachable",
    };

    /// <summary>The part named <paramref name="name"/>: its headers and its body.</summary>
    private static (string Headers, string Body) Part(string multipart, string name)
    {
        var start = multipart.IndexOf($"Content-Disposition: form-data; name=\"{name}\"", StringComparison.Ordinal);
        Assert.True(start >= 0, $"no {name} part");
        var split = multipart.IndexOf("\r\n\r\n", start, StringComparison.Ordinal);
        var end = multipart.IndexOf("\r\n--", split, StringComparison.Ordinal);
        return (multipart[start..split], multipart[(split + 4)..end]);
    }

    private static int Position(string multipart, string name) =>
        multipart.IndexOf($"name=\"{name}\"", StringComparison.Ordinal);

    // Microsoft

    [Fact]
    public void Microsoft_requires_every_phrase_and_one_complete_document()
    {
        Assert.Equal("one", MicrosoftApi.ExtractText("{\"combinedPhrases\":[{\"text\":\"one\"}]} \n"u8));
        Assert.Throws<TranscriptionException>(() => MicrosoftApi.ExtractText(
            """{"combinedPhrases":[{"text":"one"},{},{"text":"two"}]}"""u8));
        Assert.Throws<TranscriptionException>(() => MicrosoftApi.ExtractText(
            """{"combinedPhrases":[{"text":"one"}]}{}"""u8));
    }

    [Fact]
    public async Task Microsoft_posts_the_definition_and_audio_to_the_users_resource()
    {
        var handler = new RecordingHandler().Respond(HttpStatusCode.OK, """{"durationMilliseconds":900,"combinedPhrases":[{"text":"Ship it."}]}""");
        var engine = new MicrosoftEngine(new HttpClient(handler), () => "azure-key", () => " my-speech ", () => true, time: new FakeTimeProvider());

        var text = await engine.TranscribeAsync(Flac, ["Jot"], Deadline, Token);

        var request = Assert.Single(handler.Requests);
        Assert.Equal("Ship it.", text);
        Assert.Equal(HttpMethod.Post, request.Method);
        Assert.Equal(new Uri("https://my-speech.cognitiveservices.azure.com/speechtotext/transcriptions:transcribe?api-version=2025-10-15"), request.Uri);
        Assert.Equal("azure-key", request.Headers["Ocp-Apim-Subscription-Key"]);
        Assert.False(request.Headers.ContainsKey("Authorization"));
        Assert.StartsWith("multipart/form-data; boundary=", request.ContentType, StringComparison.Ordinal);
        var body = request.BodyText;
        var (definitionHeaders, definition) = Part(body, "definition");
        Assert.Contains("Content-Type: application/json", definitionHeaders, StringComparison.Ordinal);
        using var json = JsonDocument.Parse(definition);
        var enhanced = json.RootElement.GetProperty("enhancedMode");
        Assert.True(enhanced.GetProperty("enabled").GetBoolean());
        Assert.Equal("MAI-Transcribe-2.5", enhanced.GetProperty("model").GetString());
        Assert.Equal("clean", enhanced.GetProperty("modelOptions").GetProperty("transcribeStyle").GetString());
        Assert.Equal("None", json.RootElement.GetProperty("profanityFilterMode").GetString());
        Assert.Equal("Jot", json.RootElement.GetProperty("phraseList").GetProperty("phrases")[0].GetString());
        Assert.False(json.RootElement.TryGetProperty("locales", out _), "automatic language detection");
        var (audioHeaders, audio) = Part(body, "audio");
        Assert.Contains("filename=\"audio.flac\"", audioHeaders, StringComparison.Ordinal);
        Assert.Contains("Content-Type: audio/flac", audioHeaders, StringComparison.Ordinal);
        Assert.Equal("fLaC", audio);
    }

    [Fact]
    public async Task Microsoft_without_a_usable_resource_sends_nothing_and_keeps_the_recording()
    {
        var handler = new RecordingHandler();
        var engine = new MicrosoftEngine(new HttpClient(handler), () => "k", () => "https://x.cognitiveservices.azure.com", () => false);

        var error = await Assert.ThrowsAsync<TranscriptionException>(() => engine.TranscribeAsync(Flac, [], Deadline, Token));

        // A setup problem, not a bad request: the queue keeps it until Settings changes.
        Assert.Equal(TranscriptionErrorKind.ModelUnavailable, error.Kind);
        Assert.Equal("MAI-Transcribe-2.5", error.Model);
        Assert.Empty(handler.Requests);
    }

    [Theory]
    [InlineData(HttpStatusCode.OK, "valid")]
    [InlineData(HttpStatusCode.Unauthorized, "Access denied due to invalid subscription key.")]
    [InlineData(HttpStatusCode.ServiceUnavailable, "unreachable")]
    public async Task Microsoft_key_check_reads_the_locales_list(HttpStatusCode status, string expected)
    {
        var handler = new RecordingHandler().Respond(status, """{"error":{"code":"401","message":"Access denied due to invalid subscription key."}}""");
        var engine = new MicrosoftEngine(new HttpClient(handler), () => "k", () => "my-speech", () => true);

        Assert.Equal(expected, Describe(await engine.ValidateKeyAsync(Token)));
        Assert.Equal(new Uri("https://my-speech.cognitiveservices.azure.com/speechtotext/transcriptions/locales?api-version=2025-10-15"), handler.Requests[0].Uri);
        Assert.Equal("k", handler.Requests[0].Headers["Ocp-Apim-Subscription-Key"]);
    }

    [Fact]
    public async Task Microsoft_key_check_rejects_a_bad_resource_name_without_asking()
    {
        var handler = new RecordingHandler();
        var engine = new MicrosoftEngine(new HttpClient(handler), () => "k", () => "", () => true);

        Assert.Equal("Enter your Azure resource name", Describe(await engine.ValidateKeyAsync(Token)));
        Assert.Empty(handler.Requests);
    }

    // ElevenLabs

    [Fact]
    public async Task ElevenLabs_sends_its_fields_then_the_file_with_an_xi_api_key()
    {
        var handler = new RecordingHandler().Respond(HttpStatusCode.OK, """{"language_code":"en","text":"Hello world!","words":[]}""");
        var engine = new ElevenLabsEngine(new HttpClient(handler), () => "el-key", () => false, time: new FakeTimeProvider());

        var text = await engine.TranscribeAsync(Flac, ["Jot", "x<y>"], Deadline, Token);

        var request = Assert.Single(handler.Requests);
        Assert.Equal("Hello world!", text);
        Assert.Equal(new Uri("https://api.elevenlabs.io/v1/speech-to-text"), request.Uri);
        Assert.Equal("el-key", request.Headers["xi-api-key"]);
        var body = request.BodyText;
        Assert.Equal("scribe_v3", Part(body, "model_id").Body);
        Assert.Equal("false", Part(body, "tag_audio_events").Body);
        Assert.Equal("none", Part(body, "timestamps_granularity").Body);
        Assert.Equal("false", Part(body, "no_verbatim").Body);
        Assert.Equal("Jot", Part(body, "keyterms").Body);
        Assert.DoesNotContain("x<y>", body, StringComparison.Ordinal);
        Assert.True(Position(body, "keyterms") < Position(body, "file"));
        Assert.Contains("Content-Type: audio/flac", Part(body, "file").Headers, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(HttpStatusCode.OK, "valid")]
    [InlineData(HttpStatusCode.Forbidden, "valid")] // a key scoped to speech-to-text may not read the user
    [InlineData(HttpStatusCode.Unauthorized, "Invalid API key")]
    [InlineData(HttpStatusCode.InternalServerError, "unreachable")]
    public async Task ElevenLabs_key_check_reads_the_user(HttpStatusCode status, string expected)
    {
        var handler = new RecordingHandler().Respond(status, """{"detail":{"type":"authentication_error","code":"invalid_api_key","message":"Invalid API key"}}""");
        var engine = new ElevenLabsEngine(new HttpClient(handler), () => "k", () => true);

        Assert.Equal(expected, Describe(await engine.ValidateKeyAsync(Token)));
        Assert.Equal(new Uri("https://api.elevenlabs.io/v1/user"), handler.Requests[0].Uri);
    }

    // xAI

    [Fact]
    public async Task Grok_sends_the_file_last_with_a_bearer_key()
    {
        var handler = new RecordingHandler().Respond(HttpStatusCode.OK, """{"text":"Hi.","language":"en","duration":1.2,"words":[]}""");
        var engine = new GrokEngine(new HttpClient(handler), () => "xai-key", () => true, time: new FakeTimeProvider());

        var text = await engine.TranscribeAsync(Flac, ["Jot", "Kubernetes"], Deadline, Token);

        var request = Assert.Single(handler.Requests);
        Assert.Equal("Hi.", text);
        Assert.Equal(new Uri("https://api.x.ai/v1/stt"), request.Uri);
        Assert.Equal("Bearer xai-key", request.Headers["Authorization"]);
        var body = request.BodyText;
        Assert.Equal("grok-voice-transcribe-2.0", Part(body, "model").Body);
        Assert.Equal("false", Part(body, "filler_words").Body);
        Assert.Contains("\r\n\r\nKubernetes\r\n", body, StringComparison.Ordinal);
        // "Fields sent after file may be ignored."
        Assert.True(body.LastIndexOf("name=\"keyterm\"", StringComparison.Ordinal) < Position(body, "file"));
        Assert.Contains("Content-Type: audio/flac", Part(body, "file").Headers, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(HttpStatusCode.OK, """{"api_key_blocked":false,"api_key_disabled":false,"team_blocked":false}""", "valid")]
    [InlineData(HttpStatusCode.OK, """{"api_key_blocked":false,"api_key_disabled":true,"team_blocked":false}""", "This key is api key disabled")]
    [InlineData(HttpStatusCode.OK, """{"team_blocked":true}""", "This key is team blocked")]
    [InlineData(HttpStatusCode.BadRequest, """{"error":"Incorrect API key provided."}""", "Incorrect API key provided.")]
    [InlineData(HttpStatusCode.BadGateway, "", "unreachable")]
    public async Task Grok_key_check_reads_the_keys_flags(HttpStatusCode status, string body, string expected)
    {
        var handler = new RecordingHandler().Respond(status, body);
        var engine = new GrokEngine(new HttpClient(handler), () => "k", () => true);

        Assert.Equal(expected, Describe(await engine.ValidateKeyAsync(Token)));
        Assert.Equal(new Uri("https://api.x.ai/v1/api-key"), handler.Requests[0].Uri);
        Assert.Equal("Bearer k", handler.Requests[0].Headers["Authorization"]);
    }

    // Meta

    [Fact]
    public async Task Meta_sends_the_settings_part_then_the_wav_and_asks_for_json()
    {
        var handler = new RecordingHandler().Respond(HttpStatusCode.OK, """{"sessionId":"s","transcript":"hello there","audioDurationMs":1200,"turns":[]}""");
        var engine = new MetaEngine(new HttpClient(handler), () => "LLM_1_secret", time: new FakeTimeProvider());

        var text = await engine.TranscribeAsync(Wav, ["Jot"], Deadline, Token);

        var request = Assert.Single(handler.Requests);
        Assert.Equal("hello there", text);
        Assert.Equal(new Uri("https://api.meta.ai/v1/asr/transcribe"), request.Uri);
        Assert.Equal("Bearer LLM_1_secret", request.Headers["Authorization"]);
        // Anything but JSON, SSE or plain text is a 406.
        Assert.Equal("application/json", request.Headers["Accept"]);
        var body = request.BodyText;
        var (settingsHeaders, settings) = Part(body, "request");
        Assert.Contains("Content-Type: application/json", settingsHeaders, StringComparison.Ordinal);
        using var json = JsonDocument.Parse(settings);
        Assert.Equal("muse-voice-transcribe-1.0", json.RootElement.GetProperty("model").GetString());
        Assert.Equal("WAV", json.RootElement.GetProperty("audioEncoding").GetString());
        Assert.Equal("PUSH_TO_TALK", json.RootElement.GetProperty("mode").GetString());
        Assert.Equal("Jot", json.RootElement.GetProperty("keywords")[0].GetString());
        Assert.False(json.RootElement.TryGetProperty("languageBias", out _), "automatic language detection");
        var (audioHeaders, audio) = Part(body, "audio");
        Assert.Contains("filename=\"audio.wav\"", audioHeaders, StringComparison.Ordinal);
        Assert.Contains("Content-Type: audio/wav", audioHeaders, StringComparison.Ordinal);
        Assert.Equal("RIFF", audio);
        Assert.True(Position(body, "request") < Position(body, "audio"));
    }

    [Fact]
    public void Meta_leaves_keywords_out_when_there_are_none()
    {
        using var json = JsonDocument.Parse(MetaApi.RequestSettings("m", []));

        Assert.False(json.RootElement.TryGetProperty("keywords", out _));
    }

    [Theory]
    [InlineData(HttpStatusCode.OK, "valid")]
    [InlineData(HttpStatusCode.NotFound, "This key can't use muse-voice-transcribe-1.0 — model not found")]
    [InlineData(HttpStatusCode.Unauthorized, "model not found")]
    [InlineData(HttpStatusCode.ServiceUnavailable, "unreachable")]
    public async Task Meta_key_check_reads_the_model(HttpStatusCode status, string expected)
    {
        var handler = new RecordingHandler().Respond(status, """{"error":{"message":"model not found","type":"invalid_request_error"}}""");
        var engine = new MetaEngine(new HttpClient(handler), () => "k");

        Assert.Equal(expected, Describe(await engine.ValidateKeyAsync(Token)));
        Assert.Equal(new Uri("https://api.meta.ai/v1/models/muse-voice-transcribe-1.0"), handler.Requests[0].Uri);
    }

    // All four

    [Fact]
    public void Each_engine_takes_a_pinned_model_and_ignores_a_malformed_one()
    {
        var http = new HttpClient(new RecordingHandler());

        Assert.Equal("MAI-Transcribe-1.5", new MicrosoftEngine(http, () => "k", () => "r", () => true, () => " MAI-Transcribe-1.5 ").ModelId);
        Assert.Equal("scribe_v2_medical", new ElevenLabsEngine(http, () => "k", () => true, () => "scribe_v2_medical").ModelId);
        Assert.Equal("grok-voice-transcribe-3.0", new GrokEngine(http, () => "k", () => true, () => "grok-voice-transcribe-3.0").ModelId);
        Assert.Equal("muse-voice-transcribe-2.0", new MetaEngine(http, () => "k", () => "muse-voice-transcribe-2.0").ModelId);
        Assert.Equal(GrokApi.DefaultModel, new GrokEngine(http, () => "k", () => true, () => "bad model/name").ModelId);
        Assert.Equal(MetaApi.DefaultModel, new MetaEngine(http, () => "k", () => "").ModelId);
    }

    [Fact]
    public async Task No_stored_key_sends_no_auth_header()
    {
        var handler = new RecordingHandler().Respond(HttpStatusCode.Unauthorized, "");
        var engine = new GrokEngine(new HttpClient(handler), () => null, () => true, time: new FakeTimeProvider());

        var error = await Assert.ThrowsAsync<TranscriptionException>(() => engine.TranscribeAsync(Flac, [], Deadline, Token));

        Assert.Equal(TranscriptionErrorKind.Auth, error.Kind);
        Assert.False(handler.Requests[0].Headers.ContainsKey("Authorization"));
    }
}
