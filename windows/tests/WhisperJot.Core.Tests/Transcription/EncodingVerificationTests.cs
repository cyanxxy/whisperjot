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
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class EncodingVerificationTests
{
    [Fact]
    public void Multipart_preserves_file_bytes_and_field_order()
    {
        var payload = Enumerable.Range(0, 65537).Select(i => unchecked((byte)i)).ToArray();
        var cases = from size in new[] { 0, 1, 2, 255, 256, 4095, 4096, 4097, 65535, 65536, 65537 }
                    from kind in new[] { "wav", "flac" }
                    from field in new[] { "audio", "file" }
                    select (size, kind, field);
        foreach (var (size, kind, field) in cases)
        {
            var form = new Multipart();
            form.Field("model", "fixture");
            form.Field("term", "café");
            form.File(field, $"sample.{kind}", $"audio/{kind}", payload.AsSpan(0, size));
            var bytes = form.Finished();
            var prefix = $"--{form.Boundary}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nfixture\r\n"
                + $"--{form.Boundary}\r\nContent-Disposition: form-data; name=\"term\"\r\n\r\ncafé\r\n"
                + $"--{form.Boundary}\r\nContent-Disposition: form-data; name=\"{field}\"; filename=\"sample.{kind}\"\r\n"
                + $"Content-Type: audio/{kind}\r\n\r\n";
            byte[] expected = [.. Encoding.UTF8.GetBytes(prefix), .. payload[..size],
                .. Encoding.UTF8.GetBytes($"\r\n--{form.Boundary}--\r\n")];
            Assert.True(expected.AsSpan().SequenceEqual(bytes));
            Assert.True(form.Finished().AsSpan().SequenceEqual(bytes));
        }
    }

    [Fact]
    public void Every_final_block_size_and_odd_byte_is_lossless()
    {
        // RFC 9639 sections 8 and 9, checked 2026-12-26. Constant blocks
        // exercise all uncommon lengths without relying on a predictor.
        byte[] source = new byte[8193];
        for (int i = 0; i < 4096; i++)
        {
            BinaryPrimitives.WriteInt16LittleEndian(source.AsSpan(i * 2), -732);
        }
        for (int frames = 1; frames <= 4096; frames++)
        {
            var input = source.AsSpan(0, frames * 2 + 1);
            var decoded = FlacEncoderTests.MiniFlacDecoder.Decode(FlacEncoder.Encode(input));
            Assert.True(input[..^1].SequenceEqual(decoded), $"final block length={frames}");
        }
    }

    [Fact]
    public void Predictor_extremes_and_partition_edges_round_trip()
    {
        var sizes = new[] { 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 4095, 4096, 4097, 8191, 8192, 8193 };
        var cases = from n in sizes from kind in Enumerable.Range(0, 6) select (n, kind);
        foreach (var (n, kind) in cases)
        {
            var input = new byte[n * 2];
            for (int i = 0; i < n; i++)
            {
                short value = kind switch
                {
                    0 => (i & 1) == 0 ? short.MinValue : short.MaxValue,
                    1 => (short)(i - 4096),
                    2 => (short)((i % 129) * (i % 129)),
                    3 => (short)((i % 30) * (i % 30) * (i % 30)),
                    4 => i % 256 == 0 ? short.MinValue : (short)0,
                    _ => unchecked((short)(i * 19753)),
                };
                BinaryPrimitives.WriteInt16LittleEndian(input.AsSpan(i * 2), value);
            }
            var encoded = FlacEncoder.Encode(input);
            Assert.True(input.AsSpan().SequenceEqual(FlacEncoderTests.MiniFlacDecoder.Decode(encoded)), $"{n}, {kind}");
            Assert.InRange(encoded.Length, 42, 42 + input.Length + 13 * ((n + 4095) / 4096));
        }
    }

    [Fact(Explicit = true)]
    public async Task Serialized_Gemini_request_respects_the_local_total_byte_ceiling()
    {
        // Gemini audio guide and Interactions request, System.Text.Json
        // character encoding, reviewed 2026-12-26. Isolated HTTP handler.
        var token = TestContext.Current.CancellationToken;
        var pcm = new byte[450 * 32000];
        new Random(73).NextBytes(pcm);
        var flac = FlacEncoder.Encode(pcm);
        AudioLimits.CheckInlineRequest(flac.Length, TranscriptionProvider.Gemini);
        var upload = new AudioUpload(flac, "audio/flac", "audio.flac");
        using var handler = new RecordingHandler().Respond(HttpStatusCode.OK,
            """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"words"}]}]}""");
        using var http = new HttpClient(handler);
        var client = new GeminiClient(http, () => "fixture", new FakeTimeProvider());
        var result = await client.TranscribeInteractionAsync(upload, "gemini-transcribe-1", GeminiConfig.DefaultEndpoint,
            TranscriptionMode.Smart, [], [], TimeSpan.FromMinutes(2), token);
        Assert.Equal("words", result.Text);
        var body = Assert.Single(handler.Requests).Body;
        using var json = JsonDocument.Parse(body);
        var data = json.RootElement.GetProperty("input")[0].GetProperty("data");
        Assert.True(data.GetBytesFromBase64().AsSpan().SequenceEqual(flac));
        var b64 = Convert.ToBase64String(flac);
        int plus = b64.Count(ch => ch == '+');
        var encoded = data.GetRawText().Length - 2;
        Assert.False(json.RootElement.GetProperty("store").GetBoolean());
        Assert.True(body.Length <= 20_000_000,
            $"FLAC={flac.Length}, base64={b64.Length}, plus={plus}, JSON string={encoded}, request={body.Length}");
    }

    private sealed class SwitchAfterEncoding(IAudioEncoder encoder, Action change) : IAudioEncoder
    {
        public async Task<AudioUpload> EncodeAsync(string pcmPath, CancellationToken cancellationToken)
        {
            var upload = await encoder.EncodeAsync(pcmPath, cancellationToken);
            change();
            return upload;
        }
    }

    [Fact(Explicit = true)]
    public async Task OpenRouter_audio_format_matches_the_model_in_the_request()
    {
        var token = TestContext.Current.CancellationToken;
        string[] models = [OpenRouterApi.DefaultModel, "openai/gpt-transcribe", "x-ai/grok-stt-2.0"];
        var violations = new List<string>();
        var switches = from before in models from after in models select (before, after);
        var pcm = new byte[32_000];
        new Random(34).NextBytes(pcm);
        string file = Path.GetTempFileName();
        try
        {
            await File.WriteAllBytesAsync(file, pcm, token);
            foreach (var (before, after) in switches)
            {
                string choice = before;
                var clock = new FakeTimeProvider();
                using var handler = new RecordingHandler().Respond(HttpStatusCode.OK, """{"text":"words"}""");
                using var http = new HttpClient(handler);
                var policy = new FakePolicySource();
                var dictionary = new FakeDictionary();
                var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "fixture", clock), dictionary, policy, clock);
                var engine = new OpenRouterEngine(http, () => "fixture", () => choice, clock);
                var encoder = new SwitchAfterEncoding(new OpenRouterEncoder(() => OpenRouterApi.ResolveModel(choice)), () => choice = after);
                var service = new EngineTranscriptionService(engine, encoder, cleanup, policy, dictionary, () => false, clock);
                var result = await service.TranscribeAsync(file, TimeSpan.FromSeconds(1), DictationContext.Empty, token);
                Assert.Equal("words", result.RawTranscript);
                var request = Assert.Single(handler.Requests);
                var body = Encoding.Latin1.GetString(request.Body);
                string model = Assert.Single(models, m => body.Contains($"\r\n\r\n{m}\r\n", StringComparison.Ordinal));
                var start = body.IndexOf("filename=\"audio.", StringComparison.Ordinal);
                int content = body.IndexOf("\r\n\r\n", start, StringComparison.Ordinal) + 4;
                string ending = "\r\n--" + request.ContentType!.Split("boundary=", StringSplitOptions.None)[1] + "--\r\n";
                Assert.EndsWith(ending, body, StringComparison.Ordinal);
                var bytes = request.Body[content..^ending.Length];
                bool wav = bytes.AsSpan().StartsWith("RIFF"u8);
                Assert.Contains(wav ? "audio/wav" : "audio/flac", body, StringComparison.Ordinal);
                Assert.True(pcm.AsSpan().SequenceEqual(wav ? bytes[44..] : FlacEncoderTests.MiniFlacDecoder.Decode(bytes)));
                if (wav != OpenRouterApi.SendsWav(model))
                {
                    violations.Add($"{before} → {after}, request={model}, format={(wav ? "WAV" : "FLAC")}");
                }
            }
        }
        finally { File.Delete(file); }
        Assert.True(violations.Count == 0, string.Join(" | ", violations));
    }
}
