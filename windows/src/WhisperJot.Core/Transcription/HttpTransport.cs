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

using System.Globalization;
using System.Net;
using System.Net.Sockets;
using WhisperJot.Core.Network;

namespace WhisperJot.Core.Transcription;

/// <summary>A complete HTTP response: status, headers and body.</summary>
/// <param name="Status">The HTTP status code.</param>
/// <param name="Body">The full body.</param>
/// <param name="RetryAfter">The Retry-After header, as seconds, when present.</param>
internal sealed record HttpReply(int Status, byte[] Body, double? RetryAfter)
{
    internal bool RetryForbidden { get; init; }
    internal DateTimeOffset? Reset { get; init; }
}

/// <summary>HTTP policy for speech, key checks and tone. Download redirects use a separate client.</summary>
public static class ProviderHttp
{
    /// <summary>Never forward a speech request or a custom authentication header to a redirect target.</summary>
    public static SocketsHttpHandler CreateHandler() => new()
    {
        // Microsoft Learn, SocketsHttpHandler.AllowAutoRedirect, 2026-12-30.
        // Automatic redirects clear Authorization but retain vendor key headers.
        AllowAutoRedirect = false,
        ConnectTimeout = TimeoutPolicy.Connect,
        PooledConnectionLifetime = TimeSpan.FromMinutes(5),
        AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate,
    };
}

/// <summary>
/// The one place a request meets the network: a true wall-clock deadline over
/// the whole exchange (connect, upload, response) and the transport-failure
/// mapping every engine shares. <see cref="HttpClient.Timeout"/> is an
/// unrelated per-client value, so the app sets it to infinite and leaves
/// budgets to the caller.
/// </summary>
internal static class HttpTransport
{
    /// <summary>
    /// Sends the request built by <paramref name="build"/> and reads the whole
    /// body before <paramref name="deadline"/>. Throws
    /// <see cref="TranscriptionException"/> for transport failures
    /// (<see cref="TranscriptionErrorKind.Offline"/>,
    /// <see cref="TranscriptionErrorKind.Network"/>,
    /// <see cref="TranscriptionErrorKind.Timeout"/>), and
    /// <see cref="OperationCanceledException"/> only when the caller cancelled.
    /// </summary>
    public static async Task<HttpReply> SendAsync(
        HttpClient http,
        Func<HttpRequestMessage> build,
        TimeSpan deadline,
        TimeProvider time,
        CancellationToken cancellationToken,
        INetworkReachability? network = null)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (deadline <= TimeSpan.Zero)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Timeout);
        }
        var started = time.GetTimestamp();
        using var deadlineSource = new CancellationTokenSource(deadline, time);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, deadlineSource.Token);
        try
        {
            using var request = build();
            linked.Token.ThrowIfCancellationRequested();
            using var response = await http
                .SendAsync(request, HttpCompletionOption.ResponseContentRead, linked.Token)
                .ConfigureAwait(false);
            var body = await response.Content.ReadAsByteArrayAsync(linked.Token).ConfigureAwait(false);
            cancellationToken.ThrowIfCancellationRequested();
            if (time.GetElapsedTime(started) >= deadline)
            {
                throw new TranscriptionException(TranscriptionErrorKind.Timeout);
            }
            if ((int)response.StatusCode is >= 300 and < 400)
            {
                throw new TranscriptionException(TranscriptionErrorKind.RetryManually);
            }
            var headers = response.Headers;
            var wait = headers.RetryAfter?.Delta ?? (headers.RetryAfter?.Date - time.GetUtcNow());
            // OpenRouter errors and rate limits reference, 2026-12-30. Reset is Unix milliseconds.
            DateTimeOffset? reset = null;
            if (headers.TryGetValues("X-RateLimit-Reset", out var values)
                && long.TryParse(values.FirstOrDefault(), CultureInfo.InvariantCulture, out var milliseconds)
                && milliseconds >= 0 && milliseconds <= DateTimeOffset.MaxValue.ToUnixTimeMilliseconds())
            {
                reset = DateTimeOffset.FromUnixTimeMilliseconds(milliseconds);
            }
            return new HttpReply((int)response.StatusCode, body, wait?.TotalSeconds is >= 0 and var seconds ? seconds : null)
            {
                RetryForbidden = headers.TryGetValues("X-Should-Retry", out var retry)
                    && retry.Any(value => value.Trim().Equals("false", StringComparison.OrdinalIgnoreCase)),
                Reset = reset,
            };
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            // Our deadline, or the client's own timeout: either way the request ran out of time.
            throw new TranscriptionException(TranscriptionErrorKind.Timeout);
        }
        catch (HttpRequestException e)
        {
            throw Map(e, network?.Status ?? NetworkStatus.Unknown);
        }
    }

    /// <summary>For key checks: the reply, or null when no answer came back at all.</summary>
    public static async Task<HttpReply?> TryGetAsync(
        HttpClient http,
        Func<HttpRequestMessage> build,
        TimeSpan timeout,
        TimeProvider time,
        CancellationToken cancellationToken,
        INetworkReachability? network = null)
    {
        try
        {
            return await SendAsync(http, build, timeout, time, cancellationToken, network).ConfigureAwait(false);
        }
        catch (TranscriptionException)
        {
            return null;
        }
    }

    /// <summary>
    /// Transport failure → failure class. Only failures that mean "there is no
    /// network path" are <see cref="TranscriptionErrorKind.Offline"/>: those
    /// queue and drain on reconnect, so a server problem misread as offline
    /// would wait forever for a network that is already there.
    /// </summary>
    /// <remarks>
    /// A name that does not resolve is the ambiguous case, and the error alone
    /// cannot settle it: an outage and a mistyped host (the Microsoft resource
    /// name, the endpoint override) both fail this way. CFNetwork tells the two
    /// apart for the Swift side, which maps only "not connected" to offline and
    /// a bad host to network; here <paramref name="network"/> — what Windows
    /// says about connectivity — stands in for that. Unknown counts as online,
    /// as everywhere else: calling it offline parks the dictation until the next
    /// reconnect or launch.
    /// </remarks>
    internal static TranscriptionException Map(HttpRequestException error, NetworkStatus network)
    {
        var socket = FindSocketError(error);
        var unresolved = error.HttpRequestError == HttpRequestError.NameResolutionError
            || socket is SocketError.HostNotFound or SocketError.TryAgain or SocketError.NoRecovery;
        var offline = (unresolved && network == NetworkStatus.Offline)
            || socket is SocketError.NetworkDown or SocketError.NetworkUnreachable or SocketError.HostUnreachable;
        if (offline)
        {
            return new TranscriptionException(TranscriptionErrorKind.Offline, innerException: error);
        }
        var code = socket?.ToString() ?? error.HttpRequestError.ToString();
        return new TranscriptionException(TranscriptionErrorKind.Network, code, innerException: error);
    }

    private static SocketError? FindSocketError(Exception error)
    {
        for (var current = error.InnerException; current is not null; current = current.InnerException)
        {
            if (current is SocketException socket)
            {
                return socket.SocketErrorCode;
            }
        }
        return null;
    }

    /// <summary>
    /// The longest server-requested wait honoured inside a dictation, by Gemini and the other engines
    /// alike; anything longer is the retry queue's job.
    /// </summary>
    internal static readonly TimeSpan MaxInlineRetryWait = TimeSpan.FromSeconds(8);

    internal static TranscriptionException Throttle(DateTimeOffset now, double? delay, DateTimeOffset? reset = null)
    {
        if (delay is { } seconds)
        {
            if (!double.IsFinite(seconds) || seconds < 0 || seconds >= (DateTimeOffset.MaxValue - now).TotalSeconds)
            {
                return new TranscriptionException(TranscriptionErrorKind.RetryManually);
            }
            reset = now.AddSeconds(seconds);
        }
        return new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient)
        {
            RetryNotBefore = reset > now ? reset : null,
        };
    }
}
