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
using System.Net.Http.Headers;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>
/// Fetches a pinned GGUF model, resumably, and only lets it become the
/// installed model once it matches its digest.
/// </summary>
/// <remarks>
/// <para>
/// The macOS app's <c>GGUFDownloader</c>, itself a port of Hex's
/// (<c>anomalyco/hex</c>, <c>net/download.rs</c>, MIT). A 740 MB download over
/// a real connection is not one request, and the decisions carry over:
/// </para>
/// <list type="bullet">
/// <item><b>Pieces, not one stream.</b> 8 MiB per request with a <c>Range</c>
/// header and its own timeout, so a stall costs one piece and the next attempt
/// resumes from the bytes on disk.</item>
/// <item><b>Back to the original URL after a failure.</b> Hugging Face
/// redirects to a signed CDN link that expires.</item>
/// <item><b>The range the server sent is checked.</b> A 206 that does not
/// start where we asked would corrupt the file, and the digest would only
/// say so after the whole download.</item>
/// <item><b>A 200 means the range was ignored</b> (a proxy stripped it): the
/// saved prefix is replaced only by a complete response.</item>
/// <item><b>Never more than the pinned size.</b></item>
/// <item><b>Verify, then promote.</b> The installed name only ever holds a
/// file that matched its digest, which is why <see cref="GgufCatalog.IsInstalled"/>
/// may judge by size alone. A file damaged on disk afterwards is not
/// caught here; the runtime's load failure names Remove and Download as the
/// way back.</item>
/// <item><b>No content encoding.</b> Byte ranges count the bytes on the wire,
/// so a compressed reply would put decompressed bytes at encoded offsets. The
/// client handed in must not ask for compression, and a reply that is encoded
/// anyway is refused.</item>
/// </list>
/// <para>
/// One difference from the macOS version: each piece is streamed to disk as it
/// arrives instead of being held in memory, so a proxy that answers 200 with
/// the whole model costs no memory spike the size of the model.
/// </para>
/// </remarks>
public sealed partial class GgufDownloader
{
    /// <summary>Bytes asked for per request.</summary>
    internal const long PieceBytes = 8L << 20;

    /// <summary>Failed pieces in a row before the download gives up.</summary>
    internal const int Attempts = 3;

    /// <summary>
    /// How long one piece may take: a link slower than about 27 KB/s fails,
    /// Hex's trade — a download that cannot keep up should say so rather than
    /// hang for an hour.
    /// </summary>
    internal static readonly TimeSpan DefaultPieceTimeout = TimeSpan.FromMinutes(5);

    /// <summary>The pause before a failed piece is asked for again.</summary>
    internal static readonly TimeSpan RetryPause = TimeSpan.FromSeconds(2);

    /// <summary>
    /// What to tell someone whose download failed. Hex's wording: it names the
    /// two things that actually go wrong, a flaky connection and a managed
    /// network that blocks the CDN rather than the site.
    /// </summary>
    public const string FailureAdvice =
        "Check your connection, then retry. On a managed network, ask IT to allow downloads from "
        + "huggingface.co and its download CDN. Progress is kept, so a retry carries on where this left off.";

    private readonly HttpClient _http;
    private readonly FileLayoutRoot _root;
    private readonly string _userAgent;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;

    /// <summary>Creates a downloader.</summary>
    /// <param name="http">
    /// The client, without automatic decompression (see the remarks); its own
    /// timeout is ignored in favour of <see cref="DefaultPieceTimeout"/>.
    /// </param>
    /// <param name="root">The app's data folder.</param>
    /// <param name="userAgent">
    /// The app's name, so a host that rate-limits can tell what asked. No
    /// version: it would be the only thing this app tells a server about itself.
    /// </param>
    /// <param name="time">The clock for timeouts and the retry pause.</param>
    /// <param name="logger">Where log lines go.</param>
    public GgufDownloader(
        HttpClient http, FileLayoutRoot root, string userAgent, TimeProvider? time = null, ILogger<GgufDownloader>? logger = null)
    {
        _http = http;
        _root = root;
        _userAgent = userAgent;
        _time = time ?? TimeProvider.System;
        _logger = logger ?? (ILogger)NullLogger.Instance;
    }

    /// <summary>
    /// How long one piece may take; <see cref="DefaultPieceTimeout"/> unless a
    /// test, whose fake clock races ahead of real file I/O, turns it off.
    /// </summary>
    internal TimeSpan PieceTimeout { get; init; } = DefaultPieceTimeout;

    /// <summary>
    /// Downloads and installs <paramref name="model"/>, resuming from a partial
    /// file when one is there.
    /// </summary>
    /// <param name="model">The pinned model.</param>
    /// <param name="progress">Bytes on disk over the total, from 0 to 1.</param>
    /// <param name="cancellationToken">Stops the download; the bytes so far are kept.</param>
    /// <exception cref="GgufInstallException">It could not be downloaded or did not verify; the message is for the user.</exception>
    public async Task InstallAsync(GgufModel model, IProgress<double>? progress, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(model);
        if (GgufCatalog.IsInstalled(_root, model))
        {
            progress?.Report(1);
            return;
        }
        var partial = GgufCatalog.PartialPath(_root, model);
        var have = Math.Max(0, GgufCatalog.Size(partial));
        try
        {
            Directory.CreateDirectory(GgufCatalog.Directory(_root));
            if (have > model.Bytes)
            {
                File.Delete(partial);
                have = 0;
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw NotSaved(model, e);
        }
        progress?.Report((double)have / model.Bytes);

        var origin = model.DownloadUri;
        var url = origin;
        var failures = 0;
        while (have < model.Bytes)
        {
            cancellationToken.ThrowIfCancellationRequested();
            try
            {
                (have, url) = await FetchPieceAsync(url, partial, have, model, cancellationToken).ConfigureAwait(false);
                progress?.Report((double)have / model.Bytes);
                failures = 0;
            }
            catch (Exception e) when (e is HttpRequestException or HttpIOException
                || (e is OperationCanceledException && !cancellationToken.IsCancellationRequested))
            {
                failures++;
                Log.PieceFailed(_logger, failures, Attempts, e.Message);
                if (failures >= Attempts)
                {
                    // A reply that arrived wrong is said as that, not as a
                    // connection that could not be made.
                    throw new GgufInstallException(
                        e is HttpRequestException { HttpRequestError: HttpRequestError.InvalidResponse }
                            ? $"{model.DisplayName} didn't arrive intact. {FailureAdvice}"
                            : $"Couldn't download {model.DisplayName}. {FailureAdvice}",
                        e);
                }
                // A signed CDN link may have expired: ask the original again.
                url = origin;
                // Re-read rather than trusted: a piece that failed halfway
                // may have written some of its bytes.
                have = Math.Max(0, GgufCatalog.Size(partial));
                await Task.Delay(RetryPause, _time, cancellationToken).ConfigureAwait(false);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // The disk, not the network (a failed read of the response is
                // an HttpIOException, above): retrying will not help, and
                // network advice would send the user the wrong way.
                throw NotSaved(model, e);
            }
        }

        try
        {
            await PromoteAsync(partial, model, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // A scanner holding the fresh file, say. It is whole: a retry only has to rename it.
            throw NotSaved(model, e);
        }
        progress?.Report(1);
        Log.Installed(_logger, model.Id);
    }

    /// <summary>
    /// Removes the installed file and any partial download. The caller must
    /// have unloaded the model first: Windows will not delete a file that is
    /// memory-mapped.
    /// </summary>
    /// <exception cref="IOException">The file is still in use.</exception>
    public void Remove(GgufModel model)
    {
        ArgumentNullException.ThrowIfNull(model);
        File.Delete(GgufCatalog.FilePath(_root, model));
        File.Delete(GgufCatalog.PartialPath(_root, model));
    }

    /// <summary>
    /// One range request, streamed onto the end of the partial file. A reply
    /// that would corrupt it is an <see cref="HttpRequestException"/>, like any
    /// other failed exchange: the next attempt may get a better one.
    /// </summary>
    /// <returns>The bytes now on disk, and the URL the request ended at (the CDN link, for the next piece).</returns>
    private async Task<(long Have, Uri Url)> FetchPieceAsync(
        Uri url, string partial, long have, GgufModel model, CancellationToken cancellationToken)
    {
        using var timeout = new CancellationTokenSource(PieceTimeout, _time);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, timeout.Token);
        var through = Math.Min(model.Bytes, have + PieceBytes) - 1;
        using var request = new HttpRequestMessage(HttpMethod.Get, url);
        request.Headers.Range = new RangeHeaderValue(have, through);
        request.Headers.UserAgent.ParseAdd(_userAgent);
        using var response = await _http
            .SendAsync(request, HttpCompletionOption.ResponseHeadersRead, linked.Token)
            .ConfigureAwait(false);
        var landed = response.RequestMessage?.RequestUri ?? url;

        switch (response.StatusCode)
        {
            case HttpStatusCode.PartialContent:
                if (response.Content.Headers.ContentRange?.From != have)
                {
                    throw new HttpRequestException(HttpRequestError.InvalidResponse, "the server sent a different range from the one asked for");
                }
                break;
            case HttpStatusCode.OK:
                // RFC 9110 §14.2 (checked 2026-12-30) permits ignoring Range.
                // A short restart must spend a retry without erasing any progress.
                if (response.Content.Headers.ContentLength is long length && length != model.Bytes)
                {
                    throw new HttpRequestException(HttpRequestError.InvalidResponse, "the server sent the wrong model size");
                }
                break;
            default:
                throw new HttpRequestException(string.Create(CultureInfo.InvariantCulture, $"HTTP {(int)response.StatusCode}"));
        }

        if (response.Content.Headers.ContentEncoding.Count > 0)
        {
            throw new HttpRequestException(HttpRequestError.InvalidResponse, "the server sent the model compressed, so its byte ranges cannot be trusted");
        }

        await using var body = await response.Content.ReadAsStreamAsync(linked.Token).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.OK)
        {
            await RestartAsync(body, partial, model.Bytes, linked.Token).ConfigureAwait(false);
            return (model.Bytes, landed);
        }
        await using var file = new FileStream(partial, FileMode.Append, FileAccess.Write, FileShare.None);
        var written = await CopyCappedAsync(body, file, model.Bytes - have, linked.Token).ConfigureAwait(false);
        if (written == 0)
        {
            // A piece with nothing in it leaves the file as it was, so the next
            // pass would ask for the same range forever. Counted as a failed
            // piece, the retry budget ends it.
            throw new HttpRequestException(HttpRequestError.InvalidResponse, "the server sent an empty piece");
        }
        return (have + written, landed);
    }

    private static async Task RestartAsync(Stream body, string partial, long bytes, CancellationToken cancellationToken)
    {
        var restart = $"{partial}.{Guid.NewGuid():N}.restart";
        try
        {
            await using (var file = new FileStream(restart, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                if (await CopyCappedAsync(body, file, bytes, cancellationToken).ConfigureAwait(false) != bytes)
                {
                    throw new HttpRequestException(HttpRequestError.InvalidResponse, "the server sent an incomplete model");
                }
            }
            cancellationToken.ThrowIfCancellationRequested();
            File.Move(restart, partial, overwrite: true);
        }
        finally
        {
            File.Delete(restart);
        }
    }

    /// <summary>Copies until the body ends, refusing anything past <paramref name="limit"/> bytes.</summary>
    private static async Task<long> CopyCappedAsync(Stream from, Stream to, long limit, CancellationToken cancellationToken)
    {
        var buffer = new byte[81_920];
        long written = 0;
        int read;
        while ((read = await from.ReadAsync(buffer, cancellationToken).ConfigureAwait(false)) > 0)
        {
            if (written + read > limit)
            {
                throw new HttpRequestException(HttpRequestError.InvalidResponse, "the server sent more than the model's pinned size");
            }
            await to.WriteAsync(buffer.AsMemory(0, read), cancellationToken).ConfigureAwait(false);
            written += read;
        }
        return written;
    }

    private static GgufInstallException NotSaved(GgufModel model, Exception inner) =>
        new($"Couldn't save {model.DisplayName} on this PC: {inner.Message}", inner);

    /// <summary>Verify, flush, then rename over the installed name in one step.</summary>
    private async Task PromoteAsync(string partial, GgufModel model, CancellationToken cancellationToken)
    {
        try
        {
            await GgufCatalog.ValidateAsync(partial, model, cancellationToken).ConfigureAwait(false);
        }
        catch (GgufInstallException)
        {
            // Every byte arrived and they are the wrong ones: resuming would
            // only verify the same file again.
            File.Delete(partial);
            throw;
        }
        // The bytes must be durable before the rename, or a crash could leave
        // the installed name pointing at an incomplete file.
        using (var handle = File.OpenHandle(partial, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
        {
            RandomAccess.FlushToDisk(handle);
        }
        // MoveFileEx with MOVEFILE_REPLACE_EXISTING: atomic on one volume, so a
        // crash leaves the old model or the new one, never half of either.
        File.Move(partial, GgufCatalog.FilePath(_root, model), overwrite: true);
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Warning, Message = "Model download piece failed ({Failures}/{Attempts}): {Reason}")]
        public static partial void PieceFailed(ILogger logger, int failures, int attempts, string reason);

        [LoggerMessage(Level = LogLevel.Information, Message = "Installed {Model}")]
        public static partial void Installed(ILogger logger, string model);
    }
}
