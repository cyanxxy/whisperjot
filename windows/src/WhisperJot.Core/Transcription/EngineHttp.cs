// Copyright 2026 Google LLC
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
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Network;

namespace WhisperJot.Core.Transcription;

/// <summary>Maps a non-200 reply from one vendor to a failure class.</summary>
/// <param name="status">The HTTP status.</param>
/// <param name="body">The response body.</param>
public delegate TranscriptionException EngineErrorMapper(int status, ReadOnlySpan<byte> body);

/// <summary>Whether a non-200 reply is worth one wait for its <c>Retry-After</c> and one resend.</summary>
/// <param name="status">The HTTP status.</param>
/// <param name="body">The response body.</param>
public delegate bool EngineWaitRule(int status, ReadOnlySpan<byte> body);

/// <summary>
/// The HTTP plumbing the non-Gemini engines share: auth headers, the deadline
/// and the vendor's error mapping, on top of the same transport Gemini uses.
/// </summary>
public sealed class EngineHttp
{
    private static readonly TimeSpan GetTimeout = TimeSpan.FromSeconds(10);

    private readonly HttpClient _http;
    private readonly Func<IReadOnlyDictionary<string, string>> _auth;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;
    private readonly INetworkReachability? _network;

    /// <summary>Creates the helper.</summary>
    /// <param name="http">A shared client with an infinite timeout.</param>
    /// <param name="auth">The auth headers, read at request time.</param>
    /// <param name="time">The clock for deadlines.</param>
    /// <param name="logger">Where log lines go.</param>
    /// <param name="network">What the OS says about connectivity, for telling an outage from a host that does not resolve.</param>
    public EngineHttp(
        HttpClient http,
        Func<IReadOnlyDictionary<string, string>> auth,
        TimeProvider? time = null,
        ILogger? logger = null,
        INetworkReachability? network = null)
    {
        _http = http;
        _auth = auth;
        _time = time ?? TimeProvider.System;
        _logger = logger ?? NullLogger.Instance;
        _network = network;
    }

    internal EngineHttp ForRequest(TranscriptionSelection? selection)
    {
        if (selection is null)
        {
            return this;
        }
        IReadOnlyDictionary<string, string> Headers()
        {
            var headers = _auth();
            if (!selection.IsAuthorized())
            {
                throw new TranscriptionException(TranscriptionErrorKind.RetryManually);
            }
            return headers;
        }
        return new EngineHttp(_http, Headers, _time, _logger, _network);
    }

    /// <summary>
    /// Require a usable credential before any part of an upload reaches the transport.
    /// </summary>
    /// <param name="header">The header name, such as "Authorization".</param>
    /// <param name="apiKey">Reads the stored key.</param>
    /// <param name="scheme">Prepended to the key, such as "Bearer ".</param>
    public static Func<IReadOnlyDictionary<string, string>> KeyHeader(string header, Func<string?> apiKey, string scheme = "") =>
        () => apiKey()?.Trim() is { Length: > 0 } key
            ? new Dictionary<string, string>(StringComparer.Ordinal) { [header] = scheme + key }
            : throw new TranscriptionException(TranscriptionErrorKind.Auth);

    /// <summary>POSTs a multipart form; returns the 200 body or throws the mapped failure.</summary>
    public Task<byte[]> PostAsync(Uri url, Multipart form, TimeSpan deadline, string label, EngineErrorMapper mapError, CancellationToken cancellationToken) =>
        PostAsync(url, form.Finished(), form.ContentType, deadline, label, mapError, static (_, _) => false, cancellationToken);

    /// <summary>
    /// POSTs a multipart form; a reply <paramref name="waitsOnce"/> names is
    /// waited out once for its <c>Retry-After</c> (up to 8 seconds, within the
    /// deadline) and sent again. Returns the 200 body or throws the mapped failure.
    /// </summary>
    public Task<byte[]> PostAsync(
        Uri url, Multipart form, TimeSpan deadline, string label, EngineErrorMapper mapError, EngineWaitRule waitsOnce,
        CancellationToken cancellationToken) =>
        PostAsync(url, form.Finished(), form.ContentType, deadline, label, mapError, waitsOnce, cancellationToken);

    /// <summary>POSTs a body; returns the 200 body or throws the mapped failure.</summary>
    public Task<byte[]> PostAsync(
        Uri url, byte[] body, string contentType, TimeSpan deadline, string label, EngineErrorMapper mapError, CancellationToken cancellationToken) =>
        PostAsync(url, body, contentType, deadline, label, mapError, static (_, _) => false, cancellationToken);

    private async Task<byte[]> PostAsync(
        Uri url, byte[] body, string contentType, TimeSpan deadline, string label, EngineErrorMapper mapError, EngineWaitRule waitsOnce,
        CancellationToken cancellationToken)
    {
        var started = _time.GetTimestamp();
        var reply = await SendAsync(url, body, contentType, deadline, cancellationToken).ConfigureAwait(false);
        // The wait and the resend share the deadline with the first request: a slow upload told to wait
        // must not get a second full deadline.
        if (reply.Status != 200 && !reply.RetryForbidden
            && waitsOnce(reply.Status, reply.Body)
            && reply.RetryAfter is double seconds
            && seconds >= 0 && seconds <= HttpTransport.MaxInlineRetryWait.TotalSeconds
            && TimeSpan.FromSeconds(seconds) is var wait
            && _time.GetElapsedTime(started) + wait < deadline)
        {
            TranscriptionLog.WaitingForRetryAfter(_logger, label, reply.Status, seconds);
            await Task.Delay(wait, _time, cancellationToken).ConfigureAwait(false);
            var remaining = deadline - _time.GetElapsedTime(started);
            cancellationToken.ThrowIfCancellationRequested();
            if (remaining <= TimeSpan.Zero)
            {
                throw mapError(reply.Status, reply.Body);
            }
            reply = await SendAsync(url, body, contentType, remaining, cancellationToken).ConfigureAwait(false);
        }
        if (reply.Status == 200)
        {
            return reply.Body;
        }
        if (reply.Status is 413 or 415)
        {
            throw AudioLimits.UnsupportedMedia();
        }
        var error = mapError(reply.Status, reply.Body);
        TranscriptionLog.HttpFailed(_logger, label, reply.Status, error.Kind);
        throw error;
    }

    // Engines with header-dependent fallback policy own the entire retry loop.
    internal TimeProvider Time => _time;
    internal ILogger Logger => _logger;

    // Keep a standalone engine's field selection and this one dispatch on the
    // same credential, even when its key reader changes between requests.
    internal EngineHttp Authorized(out IReadOnlyDictionary<string, string> headers)
    {
        var current = _auth();
        headers = current;
        return new EngineHttp(_http, () => current, _time, _logger, _network);
    }

    internal Task<HttpReply> SendAsync(Uri url, byte[] body, string contentType, TimeSpan deadline, CancellationToken cancellationToken) =>
        HttpTransport.SendAsync(
            _http,
            () =>
            {
                var request = Request(HttpMethod.Post, url);
                request.Content = new ByteArrayContent(body);
                request.Content.Headers.TryAddWithoutValidation("Content-Type", contentType);
                request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
                return request;
            },
            deadline,
            _time,
            cancellationToken,
            _network);

    /// <summary>For key checks: the body and status, or null when no answer came back.</summary>
    public async Task<(byte[] Body, int Status)?> GetAsync(Uri url, CancellationToken cancellationToken)
    {
        var reply = await HttpTransport.TryGetAsync(_http, () => Request(HttpMethod.Get, url), GetTimeout, _time, cancellationToken, _network)
            .ConfigureAwait(false);
        return reply is null ? null : (reply.Body, reply.Status);
    }

    private HttpRequestMessage Request(HttpMethod method, Uri url)
    {
        var headers = _auth();
        var request = new HttpRequestMessage(method, url);
        foreach (var (header, value) in headers)
        {
            request.Headers.TryAddWithoutValidation(header, value);
        }
        return request;
    }
}
