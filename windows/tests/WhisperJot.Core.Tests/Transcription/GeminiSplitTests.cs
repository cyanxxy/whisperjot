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
using System.Net.Sockets;
using System.Text.Json;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Session;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class GeminiSplitTests : IDisposable
{
    private readonly RecordingHandler _handler = new();
    private readonly FakeTimeProvider _time = new();
    private readonly FakePolicySource _policy = new();
    private readonly FakeDictionary _dictionary = new();
    private readonly HttpClient _http;
    private readonly GeminiTranscriptionService _service;

    public GeminiSplitTests()
    {
        _http = new HttpClient(_handler);
        var client = new GeminiClient(_http, () => "fixture", _time);
        var cleanup = new GeminiCleanupPass(client, _dictionary, _policy, _time);
        _service = new GeminiTranscriptionService(client, cleanup, _policy, _dictionary, new FlacEncoder(), _time);
    }

    public void Dispose()
    {
        _http.Dispose();
        _handler.Dispose();
    }

    private static string Words(string text, string status = "completed") =>
        $$"""{"status":"{{status}}","steps":[{"type":"model_output","content":[{"type":"text","text":"{{text}}"}]}]}""";

    private Task<TranscriptionResult> TwoPartsAsync(CancellationToken cancellationToken) =>
        Clock.DriveAsync(_service.TranscribePartsAsync(
            [FakeEncoder.Upload, FakeEncoder.Upload], TimeSpan.FromMinutes(10), DictationContext.Empty, _policy.Current, cancellationToken), _time);

    private static byte[] Decode(RecordedRequest request)
    {
        Assert.InRange(request.Body.Length, 1, 20_000_000);
        Assert.EndsWith("/v1beta/interactions", request.Uri.AbsolutePath, StringComparison.Ordinal);
        using var document = JsonDocument.Parse(request.Body);
        Assert.False(document.RootElement.GetProperty("store").GetBoolean());
        var audio = document.RootElement.GetProperty("input")[0];
        Assert.Equal("audio/flac", audio.GetProperty("mime_type").GetString());
        return FlacEncoderTests.MiniFlacDecoder.Decode(audio.GetProperty("data").GetBytesFromBase64());
    }

    [Fact]
    public async Task Ten_minutes_split_at_the_quiet_window_preserving_every_sample_and_the_master()
    {
        // Same generator and unique 100 ms pause as the Mac encoding replay.
        const int Samples = 600 * 16_000;
        const int QuietStart = Samples / 2 + 19 * 1600;
        var pcm = new byte[Samples * 2];
        ulong state = 73;
        for (var i = 0; i < Samples; i++)
        {
            state = unchecked(state * 6364136223846793005UL + 1442695040888963407UL);
            BinaryPrimitives.WriteInt16LittleEndian(pcm.AsSpan(i * 2), unchecked((short)(state >> 32)));
        }
        pcm.AsSpan(QuietStart * 2, 1600 * 2).Clear();
        _handler.Respond(HttpStatusCode.OK, Words("first")).Respond(HttpStatusCode.OK, Words("last"));

        var token = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory();
        try
        {
            var path = FileLayout.AudioPcm(directory.FullName);
            await File.WriteAllBytesAsync(path, pcm, token);
            var result = await _service.TranscribeAsync(path, TimeSpan.FromMinutes(10), DictationContext.Empty, token);
            Assert.Equal(new TranscriptionResult("first last", "first last", "gemini-transcribe-1/smart"), result);
            Assert.Equal(2, _handler.Requests.Count);
            var first = Decode(_handler.Requests[0]);
            var last = Decode(_handler.Requests[1]);
            Assert.Equal((QuietStart + 800) * 2, first.Length);
            byte[] joined = [.. first, .. last];
            Assert.True(pcm.AsSpan().SequenceEqual(joined));
            Assert.Equal(path, Assert.Single(Directory.GetFiles(directory.FullName)));
            var saved = await File.ReadAllBytesAsync(path, token);
            Assert.True(pcm.AsSpan().SequenceEqual(saved));
        }
        finally
        {
            directory.Delete(recursive: true);
        }
    }

    [Fact]
    public async Task Exact_limit_allows_the_first_round_only_and_one_more_byte_skips_all_hint_retries()
    {
        const int Limit = 20_000_000;
        const int AudioBytes = 14_950_848;
        var token = TestContext.Current.CancellationToken;
        var upload = FakeEncoder.Upload with { Data = new byte[AudioBytes] };
        _dictionary.Vocabulary.Add("term");
        var policy = _policy.Current with { Mode = TranscriptionMode.Verbatim, Languages = new SpokenLanguages(["en"]) };
        var envelope = GeminiClient.BuildInteractionsBody(upload with { Data = ReadOnlyMemory<byte>.Empty },
            "", policy.Mode, _dictionary.Vocabulary, ["en"]).Length;
        var model = new string('a', Limit - AudioLimits.Base64Size(AudioBytes) - envelope);
        Task<TranscriptionResult> SendAsync(string name, CancellationToken cancellationToken) =>
            _service.TranscribePartsAsync([upload], TimeSpan.FromMinutes(8), DictationContext.Empty,
                policy with { Gemini = policy.Gemini with { TranscribeModel = name } }, cancellationToken);

        var tooLarge = await Assert.ThrowsAsync<TranscriptionException>(() => SendAsync(model + "a", token));
        Assert.True(AudioLimits.IsLimit(tooLarge));
        Assert.Empty(_handler.Requests);

        _handler.Respond(HttpStatusCode.OK,
            """{"status":"requires_continuation","continuation_token":"t","steps":[{"type":"model_output","content":[{"type":"text","text":"first"}]}]}""");
        var partial = await SendAsync(model, token);
        Assert.True(partial.IsPartial);
        Assert.Equal("first", partial.RawTranscript);
        Assert.Equal(Limit, Assert.Single(_handler.Requests).Body.Length);

        _handler.Respond(HttpStatusCode.OK, """{"status":"requires_continuation","continuation_token":"t","steps":[]}""");
        var noWords = await Assert.ThrowsAsync<TranscriptionException>(() => SendAsync(model, token));
        Assert.True(AudioLimits.IsLimit(noWords));
        Assert.Equal(2, _handler.Requests.Count);
    }

    [Fact]
    public async Task Short_recovered_audio_stays_one_lossless_FLAC()
    {
        var pcm = new byte[4096 * 2];
        new Random(73).NextBytes(pcm);
        var token = TestContext.Current.CancellationToken;
        var path = Path.GetTempFileName();
        try
        {
            await File.WriteAllBytesAsync(path, pcm, token);
            _handler.Respond(HttpStatusCode.OK, Words("short"));
            await _service.TranscribeAsync(path, TimeSpan.FromSeconds(0.256), DictationContext.Empty, token);
            Assert.Equal(pcm, Decode(Assert.Single(_handler.Requests)));
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public async Task Verbatim_retry_is_local_and_tone_and_replacements_see_both_parts_once()
    {
        _policy.Current = _policy.Current with { CleanupPass = true, Languages = new SpokenLanguages(["en"]) };
        _dictionary.Rules.Add(new ReplacementRule("cooper netties", "Kubernetes"));
        _handler.Respond(HttpStatusCode.OK, Words(""))
            .Respond(HttpStatusCode.OK, Words("cooper "))
            .Respond(HttpStatusCode.OK, Words(" netties rocks"))
            .Respond(HttpStatusCode.OK, """{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Cooper netties rocks."}]}}]}""");

        var result = await TwoPartsAsync(TestContext.Current.CancellationToken);
        Assert.Equal(new TranscriptionResult("cooper netties rocks", "Kubernetes rocks.",
            "gemini-transcribe-1/mixed+gemini-3.5-flash-lite"), result);
        Assert.Equal(4, _handler.Requests.Count);
        Assert.Contains("\"mode\":\"smart\"", _handler.Requests[0].BodyText, StringComparison.Ordinal);
        Assert.Contains("\"language_codes\":[\"en-US\"]", _handler.Requests[1].BodyText, StringComparison.Ordinal);
        Assert.Contains("\"mode\":\"smart\"", _handler.Requests[2].BodyText, StringComparison.Ordinal);
        Assert.Contains("cooper netties rocks", _handler.Requests[3].BodyText, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("empty", 3)]
    [InlineData("offline", 2)]
    [InlineData("timeout", 3)]
    [InlineData("malformed", 3)]
    public async Task Later_failure_salvages_validated_words(string failure, int requests)
    {
        _handler.Respond(HttpStatusCode.OK, Words(" first words "));
        _dictionary.Rules.Add(new ReplacementRule("first", "First"));
        _policy.Current = _policy.Current with { Languages = new SpokenLanguages(["en"]) };
        switch (failure)
        {
            case "empty":
                _handler.Respond(HttpStatusCode.OK, Words("")).Respond(HttpStatusCode.OK, Words(""));
                break;
            case "offline":
                _handler.Throw(new HttpRequestException("offline", new SocketException((int)SocketError.NetworkDown)));
                break;
            case "timeout":
                _handler.Hang().Hang();
                break;
            case "malformed":
                _handler.Respond(HttpStatusCode.OK, "{").Respond(HttpStatusCode.OK, "{");
                break;
            default:
                throw new ArgumentOutOfRangeException(nameof(failure));
        }
        var result = await TwoPartsAsync(TestContext.Current.CancellationToken);
        Assert.Equal(requests, _handler.Requests.Count);
        Assert.Equal(new TranscriptionResult("first words", "First words", "gemini-transcribe-1/smart", IsPartial: true), result);
    }

    [Fact]
    public async Task Partial_earlier_part_survives_join_and_tone_then_warns_and_keeps_retry_audio()
    {
        _policy.Current = _policy.Current with { CleanupPass = true };
        _handler.Respond(HttpStatusCode.OK, Words("hello", "incomplete"))
            .Respond(HttpStatusCode.OK, Words(", world"))
            .Respond(HttpStatusCode.OK, """{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Hello, world."}]}}]}""");
        var result = await TwoPartsAsync(TestContext.Current.CancellationToken);
        Assert.Equal(new TranscriptionResult("hello, world", "Hello, world.",
            "gemini-transcribe-1/smart+gemini-3.5-flash-lite", IsPartial: true), result);

        using var h = new CoordinatorHarness();
        h.Transcription.Result = result;
        var warnings = new List<MissingWords>();
        h.Coordinator.WordsMissing += (_, e) => warnings.Add(e.Why);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var layout = new FileLayout(h.Sandbox);
        var folder = Assert.Single(Directory.GetDirectories(layout.RecordingsRoot));
        var master = FileLayout.AudioPcm(folder);
        File.WriteAllBytes(master, [1, 2]);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal("Hello, world.", h.Inserter.InsertedText);
        Assert.Equal(MissingWords.ModelStoppedEarly, Assert.Single(warnings));
        var saved = Assert.IsType<SessionMeta>(SessionMetaFile.TryRead(folder));
        Assert.True(saved.IsPartial);
        Assert.Equal(SessionStatus.Inserted, saved.Status);
        Assert.Equal(result.RawTranscript, saved.RawTranscript);
        RetentionPolicy.PurgeAudioIfNeverKeep(saved, folder, RetentionPolicy.NeverKeep, NullLogger.Instance);
        Assert.Equal(0, new RetentionPolicy(layout, h.Time).PurgeExpiredAudio(RetentionPolicy.NeverKeep));
        Assert.True(File.Exists(master));
    }

    [Fact]
    public async Task Cancellation_during_second_part_never_delivers_prior_words_or_runs_tone()
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        _policy.Current = _policy.Current with { CleanupPass = true };
        _handler.Respond(HttpStatusCode.OK, Words("first"))
            .Respond(HttpStatusCode.OK, Words("last"), _ => stop.Cancel());
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => TwoPartsAsync(stop.Token));
        Assert.Equal(2, _handler.Requests.Count);
    }

    [Fact]
    public async Task First_failure_keeps_its_error_instead_of_returning_a_partial_result()
    {
        _handler.Respond(HttpStatusCode.Unauthorized);
        var failure = await Assert.ThrowsAsync<TranscriptionException>(() => TwoPartsAsync(TestContext.Current.CancellationToken));
        Assert.Equal(TranscriptionErrorKind.Auth, failure.Kind);
        Assert.Single(_handler.Requests);
    }
}
