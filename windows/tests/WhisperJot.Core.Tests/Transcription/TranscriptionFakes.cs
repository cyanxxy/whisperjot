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

using System.Collections.Concurrent;
using System.Net;
using System.Text;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>A request as the handler saw it, body included.</summary>
internal sealed record RecordedRequest(HttpMethod Method, Uri Uri, IReadOnlyDictionary<string, string> Headers, byte[] Body, string? ContentType)
{
    public string BodyText => Encoding.UTF8.GetString(Body);
}

/// <summary>
/// Scripted HTTP: each request takes the next responder in order and is
/// recorded, so tests assert on exactly what went over the wire.
/// </summary>
internal sealed class RecordingHandler : HttpMessageHandler
{
    private readonly ConcurrentQueue<Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>>> _responders = new();
    private readonly ConcurrentQueue<RecordedRequest> _requests = new();

    public IReadOnlyList<RecordedRequest> Requests => [.. _requests];

    public RecordingHandler Respond(HttpStatusCode status, string body = "", Action<HttpResponseMessage>? configure = null)
    {
        _responders.Enqueue((_, _) =>
        {
            var response = new HttpResponseMessage(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") };
            configure?.Invoke(response);
            return Task.FromResult(response);
        });
        return this;
    }

    public RecordingHandler Throw(Exception error)
    {
        _responders.Enqueue((_, _) => Task.FromException<HttpResponseMessage>(error));
        return this;
    }

    /// <summary>Never answers; completes only when the request is cancelled.</summary>
    public RecordingHandler Hang()
    {
        _responders.Enqueue(async (_, token) =>
        {
            await Task.Delay(Timeout.Infinite, token).ConfigureAwait(false);
            throw new InvalidOperationException("unreachable");
        });
        return this;
    }

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        var body = request.Content is null ? [] : await request.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
        var headers = request.Headers.ToDictionary(h => h.Key, h => string.Join(",", h.Value), StringComparer.OrdinalIgnoreCase);
        var uri = request.RequestUri ?? throw new InvalidOperationException("Request without a URI");
        _requests.Enqueue(new RecordedRequest(request.Method, uri, headers, body, request.Content?.Headers.ContentType?.ToString()));
        if (!_responders.TryDequeue(out var responder))
        {
            throw new InvalidOperationException($"Unscripted request to {uri}");
        }
        return await responder(request, cancellationToken).ConfigureAwait(false);
    }
}

internal sealed class FakePolicySource : ITranscriptionPolicySource
{
    private readonly List<DateTimeOffset> _trips = [];

    public TranscriptionPolicy Current { get; set; } = new(GeminiConfig.Default, TranscriptionMode.Smart, CleanupPass: false, UsesLegacyTranscribeEndpoint: false);

    public int DisableCount { get; private set; }

    public int RecordGateTrip(DateTimeOffset now)
    {
        _trips.RemoveAll(t => now - t >= TimeSpan.FromDays(1));
        _trips.Add(now);
        return _trips.Count;
    }

    public void DisableCleanupPass()
    {
        DisableCount++;
        Current = Current with { CleanupPass = false };
    }
}

internal sealed class FakeDictionary : IDictionarySource
{
    public List<string> Vocabulary { get; } = [];

    public List<ReplacementRule> SpellingList { get; } = [];

    public List<ReplacementRule> Rules { get; } = [];

    public IReadOnlyList<string> SanitizedVocabulary(IReadOnlyList<string> extra) =>
        [.. Vocabulary, .. extra.Where(e => !Vocabulary.Contains(e, StringComparer.OrdinalIgnoreCase))];

    public IReadOnlyList<ReplacementRule> Spellings() => SpellingList;

    public IReadOnlyList<ReplacementRule> ReplacementRules() => Rules;
}

internal sealed class FakeEncoder : IAudioEncoder
{
    public static readonly AudioUpload Upload = new(new byte[] { 1, 2, 3, 4 }, "audio/wav", "audio.wav");

    public int Calls { get; private set; }

    public Task<AudioUpload> EncodeAsync(string pcmPath, CancellationToken cancellationToken)
    {
        Calls++;
        return Task.FromResult(Upload);
    }
}

/// <summary>An engine whose answers are scripted per call.</summary>
internal sealed class FakeEngine : ITranscriptionEngine
{
    private readonly Queue<Func<IReadOnlyList<string>, string>> _answers = new();

    public string ModelId => "fake-model";

    public bool AnswersTheSameTwice { get; init; }

    public bool StopsEarly { get; init; }

    public async Task<EngineTranscript> TranscriptAsync(
        AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken) =>
        new(await TranscribeAsync(upload, keywords, deadline, cancellationToken), StopsEarly);

    public List<IReadOnlyList<string>> KeywordsSeen { get; } = [];

    public FakeEngine Answer(string text)
    {
        _answers.Enqueue(_ => text);
        return this;
    }

    public FakeEngine Fail(TranscriptionErrorKind kind, string? detail = null)
    {
        _answers.Enqueue(_ => throw new TranscriptionException(kind, detail));
        return this;
    }

    public Task<string> TranscribeAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        KeywordsSeen.Add(keywords);
        var answer = _answers.Dequeue();
        return Task.FromResult(answer(keywords));
    }
}

internal static class Clock
{
    /// <summary>
    /// Awaits <paramref name="task"/> while advancing <paramref name="time"/>, so
    /// code that waits on the injected clock (retry pauses, deadlines) finishes
    /// instantly and deterministically.
    /// </summary>
    public static async Task<T> DriveAsync<T>(Task<T> task, FakeTimeProvider time, TimeSpan? step = null)
    {
        var increment = step ?? TimeSpan.FromMilliseconds(100);
        for (var i = 0; i < 100_000 && !task.IsCompleted; i++)
        {
            await Task.Yield();
            if (!task.IsCompleted)
            {
                time.Advance(increment);
            }
        }
        return await task.ConfigureAwait(false);
    }
}
