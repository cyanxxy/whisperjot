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

using System.Buffers.Binary;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class EngineHttpTests
{
    [Fact]
    public void Multipart_keeps_field_order_and_closes()
    {
        var form = new Multipart();
        form.Field("model", "m");
        form.Field("keyterm", "Jot");
        form.File("file", "a.flac", "audio/flac", "AUDIO"u8);

        var text = Encoding.UTF8.GetString(form.Finished());

        var model = text.IndexOf("name=\"model\"", StringComparison.Ordinal);
        var term = text.IndexOf("name=\"keyterm\"", StringComparison.Ordinal);
        var file = text.IndexOf("name=\"file\"; filename=\"a.flac\"", StringComparison.Ordinal);
        Assert.True(model >= 0 && model < term && term < file, "some services ignore fields after the file");
        Assert.Contains("Content-Type: audio/flac\r\n\r\nAUDIO\r\n", text, StringComparison.Ordinal);
        Assert.EndsWith($"--{form.Boundary}--\r\n", text, StringComparison.Ordinal);
        Assert.Equal($"multipart/form-data; boundary={form.Boundary}", form.ContentType);
    }

    [Theory]
    [InlineData("""{"error":{"message":"a"}}""", "a")]
    [InlineData("""{"code":"x","error":"b"}""", "b")]
    [InlineData("""{"detail":{"message":"c"}}""", "c")]
    [InlineData("""{"message":"d"}""", "d")]
    [InlineData("<html>", null)]
    public void Error_messages_are_found_in_every_vendors_shape(string body, string? expected)
    {
        Assert.Equal(expected, Multipart.ErrorMessage(Encoding.UTF8.GetBytes(body)));
    }

    [Fact]
    public async Task Wav_wraps_the_master_in_a_canonical_header()
    {
        var path = Path.Combine(Path.GetTempPath(), $"wav-{Guid.NewGuid():N}.pcm");
        await File.WriteAllBytesAsync(path, [1, 2, 3, 4, 5], TestContext.Current.CancellationToken);
        try
        {
            var upload = await new WavEncoder().EncodeAsync(path, TestContext.Current.CancellationToken);
            var wav = upload.Data.ToArray();

            Assert.Equal(("audio/wav", "audio.wav"), (upload.MimeType, upload.FileName));
            Assert.Equal(44 + 4, wav.Length); // the odd trailing byte of a killed process is dropped
            Assert.Equal("RIFF", Encoding.ASCII.GetString(wav, 0, 4));
            Assert.Equal(36 + 4, BinaryPrimitives.ReadInt32LittleEndian(wav.AsSpan(4)));
            Assert.Equal("WAVEfmt ", Encoding.ASCII.GetString(wav, 8, 8));
            Assert.Equal(1, BinaryPrimitives.ReadInt16LittleEndian(wav.AsSpan(20)));
            Assert.Equal(1, BinaryPrimitives.ReadInt16LittleEndian(wav.AsSpan(22)));
            Assert.Equal(16_000, BinaryPrimitives.ReadInt32LittleEndian(wav.AsSpan(24)));
            Assert.Equal(32_000, BinaryPrimitives.ReadInt32LittleEndian(wav.AsSpan(28)));
            Assert.Equal(16, BinaryPrimitives.ReadInt16LittleEndian(wav.AsSpan(34)));
            Assert.Equal("data", Encoding.ASCII.GetString(wav, 36, 4));
            Assert.Equal(4, BinaryPrimitives.ReadInt32LittleEndian(wav.AsSpan(40)));
            Assert.Equal(new byte[] { 1, 2, 3, 4 }, wav[44..]);
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public async Task OpenAI_sends_fields_before_the_file_with_a_bearer_key()
    {
        var handler = new RecordingHandler().Respond(HttpStatusCode.OK, """{"text":"Hi."}""");
        var engine = new OpenAIEngine(new HttpClient(handler), () => "sk-test", time: new FakeTimeProvider());

        var text = await engine.TranscribeAsync(FakeEncoder.Upload, ["AC-42", "a<b"], TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken);

        var request = Assert.Single(handler.Requests);
        Assert.Equal("Hi.", text);
        Assert.Equal(new Uri("https://api.openai.com/v1/audio/transcriptions"), request.Uri);
        Assert.Equal("Bearer sk-test", request.Headers["Authorization"]);
        var body = request.BodyText;
        Assert.True(body.IndexOf("name=\"model\"", StringComparison.Ordinal) < body.IndexOf("name=\"file\"", StringComparison.Ordinal));
        Assert.Contains("\r\n\r\ngpt-transcribe\r\n", body, StringComparison.Ordinal);
        Assert.Contains("\r\n\r\nAC-42\r\n", body, StringComparison.Ordinal);
        Assert.DoesNotContain("a<b", body, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(" whisper-2 ", "whisper-2")]
    [InlineData("", "gpt-transcribe")]
    [InlineData("bad model/name", "gpt-transcribe")]
    public void OpenAI_model_override_falls_back_when_unusable(string? pinned, string expected)
    {
        var engine = new OpenAIEngine(new HttpClient(new RecordingHandler()), () => "k", () => pinned);

        Assert.Equal(expected, engine.ModelId);
    }

    [Theory]
    [InlineData(HttpStatusCode.OK, "valid")]
    [InlineData(HttpStatusCode.NotFound, "This key can't use gpt-transcribe")]
    [InlineData(HttpStatusCode.Unauthorized, "Incorrect API key")]
    [InlineData(HttpStatusCode.BadGateway, "unreachable")]
    public async Task OpenAI_key_check_reads_the_model_resource(HttpStatusCode status, string expected)
    {
        var handler = new RecordingHandler().Respond(status, """{"error":{"message":"Incorrect API key"}}""");
        var engine = new OpenAIEngine(new HttpClient(handler), () => "k");

        var check = await engine.ValidateKeyAsync(TestContext.Current.CancellationToken);

        Assert.Equal(expected, check switch
        {
            KeyCheck.Valid => "valid",
            KeyCheck.Rejected rejected => rejected.Message,
            _ => "unreachable",
        });
        Assert.Equal(new Uri("https://api.openai.com/v1/models/gpt-transcribe"), handler.Requests[0].Uri);
    }

    [Fact]
    public async Task OpenRouter_remembers_a_model_that_refuses_keyterms()
    {
        // OpenRouter's own refusal, as the live API words it (2026-12-04).
        var handler = new RecordingHandler()
            .Respond(HttpStatusCode.BadRequest, """{"error":{"message":"The selected model does not support keyterms. Remove the field or choose a model whose provider supports it.","code":400}}""")
            .Respond(HttpStatusCode.OK, """{"text":"Heard."}""")
            .Respond(HttpStatusCode.OK, """{"text":"Again."}""");
        var engine = new OpenRouterEngine(new HttpClient(handler), () => "sk-or-test", () => "openai/whisper-large-v3", new FakeTimeProvider());
        var token = TestContext.Current.CancellationToken;

        var first = await engine.TranscribeAsync(FakeEncoder.Upload, ["Kubernetes"], TimeSpan.FromSeconds(30), token);
        var next = await engine.TranscribeAsync(FakeEncoder.Upload, ["Kubernetes"], TimeSpan.FromSeconds(30), token);

        Assert.Equal("Heard.", first);
        Assert.Equal("Again.", next);
        var requests = handler.Requests;
        Assert.Equal(3, requests.Count);
        Assert.All(requests, r => Assert.Equal(new Uri("https://openrouter.ai/api/v1/audio/transcriptions"), r.Uri));
        Assert.Equal("Bearer sk-or-test", requests[0].Headers["Authorization"]);
        Assert.Contains("name=\"keyterms[]\"", requests[0].BodyText, StringComparison.Ordinal);
        Assert.DoesNotContain("keyterms[]", requests[1].BodyText, StringComparison.Ordinal);
        Assert.DoesNotContain("keyterms[]", requests[2].BodyText, StringComparison.Ordinal);
        Assert.Contains("\r\n\r\nopenai/whisper-large-v3\r\n", requests[1].BodyText, StringComparison.Ordinal);
    }

    [Fact]
    public async Task OpenRouter_other_bad_requests_keep_the_keyterms()
    {
        // A vendor's own 400 may be about one term: remembered, it would switch the Dictionary off until relaunch.
        var handler = new RecordingHandler()
            .Respond(HttpStatusCode.BadRequest, """{"error":{"message":"HTTP 400: Invalid request.","code":400}}""")
            .Respond(HttpStatusCode.OK, """{"text":"Fallback."}""")
            .Respond(HttpStatusCode.OK, """{"text":"Hi."}""");
        var engine = new OpenRouterEngine(new HttpClient(handler), () => "k", () => "openai/whisper-1", new FakeTimeProvider());
        var token = TestContext.Current.CancellationToken;

        Assert.Equal("Fallback.", await engine.TranscribeAsync(FakeEncoder.Upload, ["Kubernetes"], TimeSpan.FromSeconds(30), token));
        Assert.Equal("Hi.", await engine.TranscribeAsync(FakeEncoder.Upload, ["Kubernetes"], TimeSpan.FromSeconds(30), token));

        Assert.Equal(3, handler.Requests.Count);
        Assert.DoesNotContain("keyterms[]", handler.Requests[1].BodyText, StringComparison.Ordinal);
        Assert.Contains("keyterms[]", handler.Requests[2].BodyText, StringComparison.Ordinal);
    }

    [Fact]
    public async Task A_vendor_failure_gets_the_same_audio_without_keyterms_and_the_next_dictation_keeps_them()
    {
        // A 502 says the vendor failed, not why: one bad moment upstream must not switch the Dictionary off.
        var handler = new RecordingHandler()
            .Respond(HttpStatusCode.BadGateway, """{"error":{"message":"Provider returned error","code":502}}""")
            .Respond(HttpStatusCode.OK, """{"text":"Heard."}""")
            .Respond(HttpStatusCode.OK, """{"text":"Again."}""");
        var time = new FakeTimeProvider();
        var engine = new OpenRouterEngine(new HttpClient(handler), () => "k", () => "microsoft/mai-transcribe-2.5", time);
        var token = TestContext.Current.CancellationToken;

        var first = engine.TranscribeAsync(FakeEncoder.Upload, ["Kubernetes"], TimeSpan.FromSeconds(30), token);
        time.Advance(TimeSpan.FromMilliseconds(500));
        Assert.Equal("Heard.", await first);
        Assert.Equal("Again.", await engine.TranscribeAsync(FakeEncoder.Upload, ["Kubernetes"], TimeSpan.FromSeconds(30), token));

        Assert.Equal(3, handler.Requests.Count);
        Assert.Equal(
            [true, false, true],
            handler.Requests.Select(r => r.BodyText.Contains("keyterms[]", StringComparison.Ordinal)));
    }

    [Fact]
    public async Task A_real_outage_does_not_make_a_model_lose_its_keyterms()
    {
        var handler = new RecordingHandler()
            .Respond(HttpStatusCode.BadGateway, "")
            .Respond(HttpStatusCode.BadGateway, "")
            .Respond(HttpStatusCode.OK, """{"text":"Back."}""");
        var time = new FakeTimeProvider();
        var engine = new OpenRouterEngine(new HttpClient(handler), () => "k", () => "microsoft/mai-transcribe-2.5", time);
        var token = TestContext.Current.CancellationToken;

        var first = engine.TranscribeAsync(FakeEncoder.Upload, ["Kubernetes"], TimeSpan.FromSeconds(30), token);
        time.Advance(TimeSpan.FromMilliseconds(500));
        await Assert.ThrowsAsync<TranscriptionException>(() => first);
        await engine.TranscribeAsync(FakeEncoder.Upload, ["Kubernetes"], TimeSpan.FromSeconds(30), token);

        Assert.Contains("keyterms[]", handler.Requests[2].BodyText, StringComparison.Ordinal);
    }

    [Fact]
    public async Task A_model_OpenRouter_does_not_have_is_unavailable_not_a_bad_request()
    {
        // The live API answers 400, which as a bad request was uploaded again without the Dictionary and then failed for good.
        var handler = new RecordingHandler()
            .Respond(HttpStatusCode.BadRequest, """{"error":{"message":"Model microsoft/mai-transcribe-9 does not exist","code":400}}""");
        var engine = new OpenRouterEngine(new HttpClient(handler), () => "k", () => "microsoft/mai-transcribe-9", new FakeTimeProvider());

        var error = await Assert.ThrowsAsync<TranscriptionException>(() =>
            engine.TranscribeAsync(FakeEncoder.Upload, ["Kubernetes"], TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken));

        Assert.Equal(TranscriptionErrorKind.ModelUnavailable, error.Kind);
        Assert.Equal("microsoft/mai-transcribe-9", error.Model);
        Assert.Single(handler.Requests);
    }

    [Theory]
    [InlineData("microsoft/mai-transcribe-2.5", "audio/wav")]
    [InlineData("meta/muse-voice-transcribe-1.0", "audio/wav")]
    [InlineData("google/gemini-3.5-transcribe", "audio/flac")]
    public async Task OpenRouter_gets_the_audio_its_model_is_documented_with(string model, string type)
    {
        var path = Path.Combine(Path.GetTempPath(), $"or-{Guid.NewGuid():N}.pcm");
        await File.WriteAllBytesAsync(path, new byte[3200], TestContext.Current.CancellationToken);
        try
        {
            var upload = await new OpenRouterEncoder(() => model).EncodeAsync(path, TestContext.Current.CancellationToken);
            Assert.Equal(type, upload.MimeType);
        }
        finally
        {
            File.Delete(path);
        }
    }

    private const string InFlightHold =
        """{"error":{"code":402,"message":"This request would exceed your available credits given your current in-flight requests.","metadata":{"reason":"in_flight_budget_exhausted","limit_source":"openrouter_in_flight_budget"}}}""";

    [Fact]
    public async Task OpenRouter_waits_out_the_in_flight_budget_once_instead_of_reporting_no_credit()
    {
        var time = new FakeTimeProvider();
        var handler = new RecordingHandler()
            .Respond((HttpStatusCode)402, InFlightHold, r => r.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(2)))
            .Respond(HttpStatusCode.OK, """{"text":"Settled."}""");
        var engine = new OpenRouterEngine(new HttpClient(handler), () => "k", time: time);

        var dictation = engine.TranscribeAsync(FakeEncoder.Upload, [], TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken);
        for (var step = 0; step < 100 && !dictation.IsCompleted; step++)
        {
            await Task.Yield();
            if (handler.Requests.Count == 1)
            {
                time.Advance(TimeSpan.FromMilliseconds(500));
            }
        }

        Assert.Equal("Settled.", await dictation);
        Assert.Equal(2, handler.Requests.Count);
    }

    [Fact]
    public async Task OpenRouter_in_flight_budget_without_a_retry_after_is_a_short_wait_not_out_of_credit()
    {
        var handler = new RecordingHandler().Respond((HttpStatusCode)402, InFlightHold);
        var engine = new OpenRouterEngine(new HttpClient(handler), () => "k", time: new FakeTimeProvider());

        var error = await Assert.ThrowsAsync<TranscriptionException>(() =>
            engine.TranscribeAsync(FakeEncoder.Upload, [], TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken));

        Assert.Equal(TranscriptionErrorKind.RateLimitedTransient, error.Kind);
        Assert.Single(handler.Requests);
    }

    [Theory]
    [InlineData(HttpStatusCode.OK, "valid")]
    [InlineData(HttpStatusCode.Unauthorized, "Check your OpenRouter API key.")]
    [InlineData(HttpStatusCode.BadGateway, "unreachable")]
    // Asked too often says nothing about the key: refused, the old one stayed in place.
    [InlineData(HttpStatusCode.TooManyRequests, "unreachable")]
    public async Task OpenRouter_key_check_reads_the_key_alone(HttpStatusCode status, string expected)
    {
        var handler = new RecordingHandler().Respond(status, status == HttpStatusCode.OK
            ? """{"data":{"is_management_key":false}}""" : """{"error":{"message":"User not found.","code":401}}""");
        var engine = new OpenRouterEngine(new HttpClient(handler), () => "k", () => "nobody/no-such-model");

        var check = await engine.ValidateKeyAsync(TestContext.Current.CancellationToken);

        Assert.Equal(expected, check switch
        {
            KeyCheck.Valid => "valid",
            KeyCheck.Rejected rejected => rejected.Message,
            _ => "unreachable",
        });
        // A model name, right or wrong, never decides whether a key is saved.
        Assert.Equal(new Uri("https://openrouter.ai/api/v1/key"), Assert.Single(handler.Requests).Uri);
    }

    [Theory]
    [InlineData("openai/whisper-1", "openai/whisper-1")]
    [InlineData("whisper-1", "google/gemini-3.5-transcribe")]
    [InlineData("", "google/gemini-3.5-transcribe")]
    public void OpenRouter_model_override_needs_a_vendor(string pinned, string expected)
    {
        Assert.Equal(expected, new OpenRouterEngine(new HttpClient(new RecordingHandler()), () => "k", () => pinned).ModelId);
        Assert.NotNull(TranscriptionProvider.OpenAI.ModelOverrideProblem("openai/whisper-1"));
    }

    [Fact]
    public async Task OpenRouter_catalog_offers_only_models_that_can_be_pinned()
    {
        var handler = new RecordingHandler().Respond(HttpStatusCode.OK,
            """{"data":[{"id":"openai/whisper-1","name":"OpenAI: Whisper"},{"id":"google/gemini-3.5-transcribe"},{"id":"microsoft/mai-transcribe-2.5","name":"Microsoft AI: MAI-Transcribe 2.5"},{"id":"bare"},{"name":"no id"}]}""");

        using var http = new HttpClient(handler);

        var models = await OpenRouterApi.TranscriptionModelsAsync(http, TestContext.Current.CancellationToken);

        // Only the supported models are offered, not everything OpenRouter lists.
        Assert.Equal(
            [
                new OpenRouterModel("google/gemini-3.5-transcribe", "google/gemini-3.5-transcribe"),
                new OpenRouterModel("microsoft/mai-transcribe-2.5", "Microsoft AI: MAI-Transcribe 2.5"),
            ],
            models);
        Assert.Equal(new Uri("https://openrouter.ai/api/v1/models?output_modalities=transcription"), handler.Requests[0].Uri);
        Assert.False(handler.Requests[0].Headers.ContainsKey("Authorization"));
        Assert.Empty(OpenRouterApi.Catalog("garbage"u8));
    }
}
