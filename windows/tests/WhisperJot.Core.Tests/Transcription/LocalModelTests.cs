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
using System.Net.Http.Headers;
using System.Security.Cryptography;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>A data folder of its own and a small pinned "model" whose bytes are known.</summary>
internal sealed class ModelSandbox : IDisposable
{
    public readonly byte[] Bytes = RandomNumberGenerator.GetBytes(4096);

    public ModelSandbox()
    {
        Root = new FileLayoutRoot(Path.Combine(Path.GetTempPath(), "local-model-" + Guid.NewGuid().ToString("N")));
        Model = new GgufModel(
            "test-model", "Test Model", "", "owner/repo", "0123abcd", "test.gguf", Bytes.Length,
            Convert.ToHexStringLower(SHA256.HashData(Bytes)), "parakeet", [], "MIT");
    }

    public FileLayoutRoot Root { get; }

    public GgufModel Model { get; }

    public string Installed => GgufCatalog.FilePath(Root, Model);

    public string Partial => GgufCatalog.PartialPath(Root, Model);

    public void Dispose()
    {
        try
        {
            Directory.Delete(Root.Root, recursive: true);
        }
        catch (DirectoryNotFoundException)
        {
        }
    }

    public void Write(string path, ReadOnlySpan<byte> bytes)
    {
        Directory.CreateDirectory(GgufCatalog.Directory(Root));
        File.WriteAllBytes(path, bytes.ToArray());
    }
}

public sealed class GgufDownloaderTests : IDisposable
{
    private readonly ModelSandbox _box = new();
    private readonly FakeTimeProvider _time = new();
    private readonly RecordingHandler _http = new();

    public void Dispose()
    {
        _http.Dispose();
        _box.Dispose();
    }

    private Task<bool> Install()
    {
        // No piece timeout: the clock is driven forward to skip retry pauses,
        // and on a slow runner it would otherwise pass five minutes while a
        // piece is still being written.
        var downloader = new GgufDownloader(new HttpClient(_http), _box.Root, "WhisperJot", _time)
        {
            PieceTimeout = Timeout.InfiniteTimeSpan,
        };
        return Clock.DriveAsync(Run(), _time, GgufDownloader.RetryPause);

        async Task<bool> Run()
        {
            await downloader.InstallAsync(_box.Model, null, CancellationToken.None);
            return true;
        }
    }

    private void Piece(long from, ReadOnlySpan<byte> bytes)
    {
        var body = bytes.ToArray();
        _http.Respond(HttpStatusCode.PartialContent, configure: r =>
        {
            r.Content = new ByteArrayContent(body);
            r.Content.Headers.ContentRange = new ContentRangeHeaderValue(from, from + body.Length - 1, _box.Model.Bytes);
        });
    }

    private void Whole(byte[] body) =>
        _http.Respond(HttpStatusCode.OK, configure: r => r.Content = new ByteArrayContent(body));

    [Fact]
    public async Task A_partial_download_carries_on_from_its_last_byte()
    {
        _box.Write(_box.Partial, _box.Bytes.AsSpan(0, 1000));
        Piece(1000, _box.Bytes.AsSpan(1000));

        await Install();

        Assert.Equal(_box.Bytes, await File.ReadAllBytesAsync(_box.Installed, TestContext.Current.CancellationToken));
        Assert.False(File.Exists(_box.Partial));
        var request = Assert.Single(_http.Requests);
        Assert.Equal($"bytes=1000-{_box.Bytes.Length - 1}", request.Headers["Range"]);
        Assert.Equal("WhisperJot", request.Headers["User-Agent"]);
        Assert.Contains("/resolve/0123abcd/test.gguf", request.Uri.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public async Task A_server_that_ignores_the_range_restarts_the_file_instead_of_appending()
    {
        _box.Write(_box.Partial, new byte[1000]);
        Whole(_box.Bytes);

        await Install();

        Assert.Equal(_box.Bytes, await File.ReadAllBytesAsync(_box.Installed, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task A_piece_from_the_wrong_offset_is_refused_and_asked_for_again()
    {
        _box.Write(_box.Partial, _box.Bytes.AsSpan(0, 1000));
        Piece(0, _box.Bytes.AsSpan(0, 1000));
        Piece(1000, _box.Bytes.AsSpan(1000));

        await Install();

        Assert.Equal(_box.Bytes, await File.ReadAllBytesAsync(_box.Installed, TestContext.Current.CancellationToken));
        Assert.Equal(2, _http.Requests.Count);
    }

    [Fact]
    public async Task Bytes_that_do_not_match_the_digest_never_become_the_model()
    {
        var wrong = (byte[])_box.Bytes.Clone();
        wrong[^1] ^= 0xFF;
        Whole(wrong);

        var error = await Assert.ThrowsAsync<GgufInstallException>(Install);

        Assert.Contains("digest", error.Message, StringComparison.Ordinal);
        Assert.False(File.Exists(_box.Installed));
        // Resuming would only verify the same wrong bytes again.
        Assert.False(File.Exists(_box.Partial));
    }

    [Fact]
    public async Task A_server_sending_more_than_the_pin_fails_after_three_tries_with_advice()
    {
        var tooBig = new byte[_box.Bytes.Length + 1];
        Whole(tooBig);
        Whole(tooBig);
        Whole(tooBig);

        var error = await Assert.ThrowsAsync<GgufInstallException>(Install);

        // Not "couldn't download": the connection worked and the bytes did not.
        Assert.Contains("didn't arrive intact", error.Message, StringComparison.Ordinal);
        Assert.Contains("huggingface.co", error.Message, StringComparison.Ordinal);
        Assert.Equal(GgufDownloader.Attempts, _http.Requests.Count);
        Assert.False(File.Exists(_box.Installed));
        Assert.True(GgufCatalog.Size(_box.Partial) <= _box.Model.Bytes);
    }

    [Fact]
    public async Task A_connection_that_keeps_failing_is_reported_as_one()
    {
        for (var i = 0; i < GgufDownloader.Attempts; i++)
        {
            _http.Throw(new HttpRequestException(HttpRequestError.ConnectionError, "refused"));
        }

        var error = await Assert.ThrowsAsync<GgufInstallException>(Install);

        Assert.StartsWith("Couldn't download Test Model.", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task A_compressed_reply_is_refused_because_its_ranges_count_other_bytes()
    {
        for (var i = 0; i < GgufDownloader.Attempts; i++)
        {
            _http.Respond(HttpStatusCode.OK, configure: r =>
            {
                r.Content = new ByteArrayContent(_box.Bytes);
                r.Content.Headers.ContentEncoding.Add("gzip");
            });
        }

        await Assert.ThrowsAsync<GgufInstallException>(Install);

        Assert.False(File.Exists(_box.Installed));
        Assert.False(File.Exists(_box.Partial));
    }

    [Fact]
    public async Task An_installed_model_is_not_downloaded_again()
    {
        _box.Write(_box.Installed, _box.Bytes);

        await Install();

        Assert.Empty(_http.Requests);
    }
}

public sealed class LocalModelEngineTests : IDisposable
{
    private readonly ModelSandbox _box = new();
    private readonly FakeTimeProvider _time = new();
    private readonly FakeRuntime _runtime = new();

    public LocalModelEngineTests() => _chosen = _box.Model;

    public void Dispose() => _box.Dispose();

    private sealed class FakeRuntime : ILocalSpeechRuntime
    {
        public Func<Task<string>> Answer { get; set; } = () => Task.FromResult(" hello world ");

        public bool StopsEarly { get; set; }

        public CancellationToken Token { get; private set; }

        public float[]? Samples { get; private set; }

        public IReadOnlyList<string>? Vocabulary { get; private set; }

        public string? Language { get; private set; }

        public async Task<ClipRun> TranscribeAsync(
            GgufModel model, float[] samples, IReadOnlyList<string> vocabulary, string? language, TimeSpan budget,
            CancellationToken cancellationToken)
        {
            Token = cancellationToken;
            Samples = samples;
            Language = language;
            Vocabulary = vocabulary;
            return new ClipRun(await Answer(), StopsEarly);
        }
    }

    private GgufModel? _chosen;

    private LocalModelEngine Engine() => new(() => _chosen, _ => "nl", _box.Root, _runtime, _time);

    private static AudioUpload Pcm(params short[] samples)
    {
        var bytes = new byte[samples.Length * 2];
        Buffer.BlockCopy(samples, 0, bytes, 0, bytes.Length);
        return new AudioUpload(bytes, RawPcmEncoder.MimeType, "audio.pcm");
    }

    private void InstallModel() => _box.Write(_box.Installed, _box.Bytes);

    [Fact]
    public async Task A_chosen_import_that_was_removed_waits_instead_of_running_another_model()
    {
        _chosen = null;

        var error = await Assert.ThrowsAsync<TranscriptionException>(
            () => Engine().TranscribeAsync(Pcm(1, 2, 3), [], TimeSpan.FromMinutes(1), CancellationToken.None));

        Assert.Equal(TranscriptionErrorKind.ModelUnavailable, error.Kind);
        Assert.Null(_runtime.Samples);
    }

    [Fact]
    public async Task A_model_not_yet_downloaded_is_a_model_failure_that_waits_for_it()
    {
        var error = await Assert.ThrowsAsync<TranscriptionException>(
            () => Engine().TranscribeAsync(Pcm(1, 2, 3), [], TimeSpan.FromMinutes(1), CancellationToken.None));

        // ModelUnavailable parks the recording until the download drains it;
        // LocalModel would retry it against a model that is not there.
        Assert.Equal(TranscriptionErrorKind.ModelUnavailable, error.Kind);
        Assert.Equal("test-model", error.Model);
        Assert.Contains("Download Test Model", error.Detail, StringComparison.Ordinal);
        Assert.Null(_runtime.Samples);
    }

    [Fact]
    public async Task The_master_reaches_the_model_as_floats_padded_to_its_shortest_input()
    {
        InstallModel();

        var text = await Engine().TranscribeAsync(
            Pcm(16384, -32768, 0), ["Kubernetes"], TimeSpan.FromMinutes(1), TestContext.Current.CancellationToken);

        Assert.Equal("hello world", text);
        var samples = _runtime.Samples!;
        Assert.Equal(24_000, samples.Length); // 1.5 s at 16 kHz
        Assert.Equal([0.5f, -1f, 0f], samples[..3]);
        Assert.All(samples[3..], s => Assert.Equal(0f, s));
        Assert.Equal(["Kubernetes"], _runtime.Vocabulary);
        Assert.Equal("nl", _runtime.Language);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task A_model_that_stopped_early_says_so(bool stopsEarly)
    {
        InstallModel();
        _runtime.StopsEarly = stopsEarly;

        var heard = await Engine().TranscriptAsync(Pcm(1), [], TimeSpan.FromMinutes(1), TestContext.Current.CancellationToken);

        Assert.Equal(new EngineTranscript("hello world", stopsEarly), heard);
    }

    [Fact]
    public void A_long_recording_is_not_padded_and_a_torn_last_sample_is_dropped()
    {
        var samples = LocalModelEngine.Samples(new byte[(2 * 40_000) + 1]);

        Assert.Equal(40_000, samples.Length);
    }

    [Fact]
    public async Task A_recording_with_no_samples_is_empty_without_running_the_model()
    {
        InstallModel();

        var error = await Assert.ThrowsAsync<TranscriptionException>(
            () => Engine().TranscribeAsync(Pcm(), [], TimeSpan.FromMinutes(1), CancellationToken.None));

        Assert.Equal(TranscriptionErrorKind.EmptyTranscript, error.Kind);
        Assert.Null(_runtime.Samples);
    }

    [Fact]
    public async Task A_slow_run_gets_real_time_plus_the_load_even_past_the_shared_deadline()
    {
        InstallModel();
        var finished = new TaskCompletionSource<string>();
        _runtime.Answer = () => finished.Task;
        // Ten seconds of audio with a 5 s deadline: the budget is 70 s.
        var run = Engine().TranscribeAsync(Pcm(new short[160_000]), [], TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);

        _time.Advance(TimeSpan.FromSeconds(60));
        await Task.Yield();
        Assert.False(run.IsCompleted);
        finished.SetResult("late but right");

        Assert.Equal("late but right", await run);
    }

    [Fact]
    public async Task A_run_past_the_deadline_is_a_local_model_failure_not_a_network_one()
    {
        InstallModel();
        var never = new TaskCompletionSource<string>();
        _runtime.Answer = () => never.Task;

        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Clock.DriveAsync(
            Engine().TranscribeAsync(Pcm(1), [], TimeSpan.FromSeconds(30), CancellationToken.None), _time, TimeSpan.FromSeconds(1)));

        Assert.Equal(TranscriptionErrorKind.LocalModel, error.Kind);
        Assert.True(_runtime.Token.IsCancellationRequested); // the pieces not yet run must not hold up the next dictation
    }
}
