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
using Microsoft.Extensions.Time.Testing;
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
}
